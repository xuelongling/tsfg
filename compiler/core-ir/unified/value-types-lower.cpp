// SPDX-License-Identifier: MIT
// Wave 2 Value-Plane Lowering (`FixedArray<T, N>` bounds-checked value-copy lowering and unboxed
// `@value` tagged-union lowering into padding-free canonical structs).
#include "value-types-lower.h"
#include <algorithm>
#include <map>
#include <set>

namespace tsfg::unified {

namespace {

void addVtLowerDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
                    std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = "r01-types";
  d.phase = "types";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

std::string sanitizeVtId(llvm::StringRef s) {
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

std::vector<std::string> splitUnionSorted(llvm::StringRef raw) {
  std::vector<std::string> parts;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= raw.size(); ++i) {
    if (i < raw.size()) {
      char c = raw[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>' || c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto p = raw.slice(start, i).trim();
        if (!p.empty()) parts.push_back(p.str());
        start = i + 1;
      }
    } else {
      auto p = raw.slice(start, i).trim();
      if (!p.empty()) parts.push_back(p.str());
    }
  }
  std::sort(parts.begin(), parts.end());
  return parts;
}

std::string canonicalUnionKey(llvm::StringRef raw) {
  auto parts = splitUnionSorted(stripNullish(raw));
  std::string out;
  for (size_t i = 0; i < parts.size(); ++i) {
    if (i > 0) out.push_back('|');
    out += parts[i];
  }
  return out;
}

std::unique_ptr<HirExpr> cloneVtExpr(const HirExpr *e) {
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
  out->left = cloneVtExpr(e->left.get());
  out->right = cloneVtExpr(e->right.get());
  out->cond = cloneVtExpr(e->cond.get());
  out->thenExpr = cloneVtExpr(e->thenExpr.get());
  out->elseExpr = cloneVtExpr(e->elseExpr.get());
  out->receiver = cloneVtExpr(e->receiver.get());
  for (const auto &a : e->args) out->args.push_back(cloneVtExpr(a.get()));
  for (const auto &p : e->props) out->props.push_back({p.key, cloneVtExpr(p.value.get()), p.spread});
  out->prefix = e->prefix;
  out->optional = e->optional;
  out->delegate = e->delegate;
  out->typeArgs = e->typeArgs;
  out->convKind = e->convKind;
  out->span = e->span;
  return out;
}

std::unique_ptr<HirExpr> mkVtLocal(const std::string &name, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "local"; e->name = name; e->type = ty; e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtInt(const std::string &ty, int64_t val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit"; e->type = ty; e->intVal = std::to_string(val); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtU32(uint32_t val, const HirSpan &sp) {
  return mkVtInt("u32", static_cast<int64_t>(val), sp);
}

std::unique_ptr<HirExpr> mkVtBool(bool val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "bool_lit"; e->type = "bool"; e->boolVal = val; e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtStr(const std::string &s, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "str_lit"; e->type = "string"; e->strVal = s; e->codeUnits = utf8ToUtf16(s); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtFloat(const std::string &ty, const std::string &val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "float_lit"; e->type = ty; e->floatVal = val; e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtDefault(llvm::StringRef ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->span = sp; e->type = ty.str();
  if (ty == "bool" || ty == "boolean") { e->kind = "bool_lit"; e->boolVal = false; }
  else if (ty == "f16" || ty == "f32" || ty == "f64" || ty == "number") { e->kind = "float_lit"; e->floatVal = "0.0"; }
  else if (isIntScalarType(ty) || ty == "fx32" || ty == "fx64") { e->kind = "int_lit"; e->intVal = "0"; }
  else if (ty == "string") { e->kind = "str_lit"; }
  else if (isHandleType(ty)) { e->kind = "int_lit"; e->type = "u64"; e->intVal = "0"; }
  else { e->kind = "undef"; }
  return e;
}

std::unique_ptr<HirExpr> mkVtConv(const std::string &dstTy, const std::string &kind,
                                  std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "convert"; e->type = dstTy; e->convKind = kind; e->left = std::move(src); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtBin(const std::string &op, const std::string &ty,
                                 std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r,
                                 const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "binary"; e->op = op; e->type = ty; e->left = std::move(l); e->right = std::move(r); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtMath1(const std::string &op, const std::string &retTy,
                                   std::unique_ptr<HirExpr> a, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "math_op"; e->op = op; e->name = op; e->type = retTy; e->args.push_back(std::move(a)); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtMath2(const std::string &op, const std::string &retTy,
                                   std::unique_ptr<HirExpr> a, std::unique_ptr<HirExpr> b, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "math_op"; e->op = op; e->name = op; e->type = retTy;
  e->args.push_back(std::move(a)); e->args.push_back(std::move(b)); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtVecOp(const std::string &op, const std::string &ownerTy,
                                   std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "vec_op"; e->op = op; e->ownerType = ownerTy; e->type = ownerTy;
  e->args = std::move(args); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtPropGet(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                                     const std::string &name, int32_t fieldIdx,
                                     const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_get"; e->ownerType = ownerTy; e->name = name; e->fieldIndex = fieldIdx;
  e->type = ty; e->receiver = std::move(recv); e->span = sp;
  return e;
}

std::unique_ptr<HirExpr> mkVtCall(const std::string &target, const std::string &name,
                                  const std::string &retTy,
                                  std::vector<std::unique_ptr<HirExpr>> args,
                                  const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "call"; e->target = target; e->name = name; e->op = name;
  e->type = retTy; e->args = std::move(args); e->span = sp;
  return e;
}

HirStmt mkVtReturn(std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  HirStmt s; s.kind = "return"; s.expr = std::move(val); s.span = sp;
  return s;
}

HirStmt mkVtVar(const std::string &name, const std::string &ty, bool mut,
                std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s; s.kind = "var"; s.name = name; s.type = ty;
  s.mutableVar = mut; s.expr = std::move(init); s.span = sp;
  return s;
}

std::unique_ptr<HirExpr> packScalarToWord(std::unique_ptr<HirExpr> val, llvm::StringRef srcTy,
                                          llvm::StringRef wordTy, const HirSpan &sp) {
  if (srcTy == "fx32") srcTy = "i32";
  if (srcTy == "fx64") srcTy = "i64";
  if (isHandleType(srcTy) && wordTy == "u64") return val;
  if (srcTy == wordTy) return val;
  if (srcTy == "f16" && wordTy == "u32") {
    return mkVtConv("u32", "wrap", mkVtConv("u16", "reinterpret", std::move(val), sp), sp);
  }
  if (srcTy == "f32" && wordTy == "u32") return mkVtConv("u32", "reinterpret", std::move(val), sp);
  if ((srcTy == "f64" || srcTy == "number") && wordTy == "u64") return mkVtConv("u64", "reinterpret", std::move(val), sp);
  if (srcTy == "bool" || srcTy == "boolean") {
    auto t = std::make_unique<HirExpr>();
    t->kind = "ternary"; t->type = wordTy.str(); t->cond = std::move(val);
    t->thenExpr = mkVtInt(wordTy.str(), 1, sp);
    t->elseExpr = mkVtInt(wordTy.str(), 0, sp);
    t->span = sp;
    return t;
  }
  return mkVtConv(wordTy.str(), "wrap", std::move(val), sp);
}

std::unique_ptr<HirExpr> unpackWordToScalar(std::unique_ptr<HirExpr> word, llvm::StringRef wordTy,
                                            llvm::StringRef dstTy, const HirSpan &sp) {
  if (dstTy == "fx32") dstTy = "i32";
  if (dstTy == "fx64") dstTy = "i64";
  if (isHandleType(dstTy) && wordTy == "u64") return word;
  if (dstTy == wordTy) return word;
  if (dstTy == "f16" && wordTy == "u32") {
    return mkVtConv("f16", "reinterpret", mkVtConv("u16", "wrap", std::move(word), sp), sp);
  }
  if (dstTy == "f32" && wordTy == "u32") return mkVtConv("f32", "reinterpret", std::move(word), sp);
  if ((dstTy == "f64" || dstTy == "number") && wordTy == "u64") return mkVtConv(dstTy.str(), "reinterpret", std::move(word), sp);
  if (dstTy == "bool" || dstTy == "boolean") return mkVtBin("!==", "bool", std::move(word), mkVtInt(wordTy.str(), 0, sp), sp);
  return mkVtConv(dstTy.str(), "wrap", std::move(word), sp);
}

const TaggedUnionLayoutMeta *findUnionByTypeStr(llvm::StringRef rawType,
                                                const ValueTypesModuleInfo &info) {
  if (rawType.empty() || info.taggedUnions.empty()) return nullptr;
  std::string s = stripNullish(rawType);
  for (const auto &u : info.taggedUnions) {
    if (u.unionId == s || u.synthTypeId == s) return &u;
  }
  auto it = info.unionByTypeKey.find(canonicalUnionKey(s));
  return it != info.unionByTypeKey.end() ? &info.taggedUnions[it->second] : nullptr;
}

std::string rewriteTypeStrForLower(llvm::StringRef rawType, const ValueTypesModuleInfo &info) {
  std::string s = stripNullish(rawType);
  std::string elem;
  uint32_t n = 0;
  if (parseFixedArrayType(s, elem, n)) {
    return "Array<" + rewriteTypeStrForLower(elem, info) + ">";
  }
  if (const auto *u = findUnionByTypeStr(s, info)) return u->synthTypeId;
  return rawType.str();
}

std::string normalizeIdxTyForFa(llvm::StringRef t) {
  if (t == "u64" || t == "usize") return "u64";
  if (t == "i64" || t == "isize") return "i64";
  if (t == "u32" || t == "u16" || t == "u8") return "u32";
  return "i32";
}

std::unique_ptr<HirExpr> widenSub32Idx(std::unique_ptr<HirExpr> idx, llvm::StringRef rawIdxTy,
                                       const HirSpan &sp) {
  if (rawIdxTy == "u8" || rawIdxTy == "u16") {
    return mkVtConv("u32", "wrap", std::move(idx), sp);
  }
  if (rawIdxTy == "i8" || rawIdxTy == "i16") {
    return mkVtConv("i32", "checked", std::move(idx), sp);
  }
  return idx;
}

std::string fixedArrayHelperKey(llvm::StringRef origElemTy, uint32_t n, llvm::StringRef idxTy) {
  return sanitizeVtId(origElemTy) + "_" + std::to_string(n) + "_" + sanitizeVtId(idxTy);
}

HirStmt makeFaBoundsGuard(const std::string &idxTy, uint32_t n, const HirSpan &sp) {
  HirStmt guard;
  guard.kind = "if";
  guard.span = sp;
  if (idxTy == "i32" || idxTy == "i64") {
    guard.cond = mkVtBin("||", "bool",
                         mkVtBin("<", "bool", mkVtLocal("i", idxTy, sp), mkVtInt(idxTy, 0, sp), sp),
                         mkVtBin(">=", "bool", mkVtLocal("i", idxTy, sp), mkVtInt(idxTy, n, sp), sp), sp);
  } else {
    guard.cond = mkVtBin(">=", "bool", mkVtLocal("i", idxTy, sp), mkVtInt(idxTy, n, sp), sp);
  }
  auto trap = std::make_unique<HirExpr>();
  trap->kind = "trap_bounds"; trap->type = "void"; trap->span = sp;
  HirStmt ts; ts.kind = "expr"; ts.expr = std::move(trap); ts.span = sp;
  guard.thenStmts.push_back(std::move(ts));
  return guard;
}

bool isVtHelperTarget(llvm::StringRef target) {
  return target.starts_with("vt_fa_") || target.starts_with("vt_val_") || target.starts_with("vt_tu_");
}

bool isFreshValueExpr(const HirExpr *e) {
  if (!e) return true;
  if (e->kind == "array_lit" || e->kind == "object_lit" || e->kind == "undef" ||
      e->kind == "int_lit" || e->kind == "float_lit" || e->kind == "bool_lit" ||
      e->kind == "str_lit" || e->kind == "null") {
    return true;
  }
  if (e->kind == "call" &&
      (llvm::StringRef(e->target).starts_with("vt_fa_alloc:") ||
       llvm::StringRef(e->target).starts_with("vt_fa_clone:") ||
       llvm::StringRef(e->target).starts_with("vt_val_clone:") ||
       llvm::StringRef(e->target).starts_with("vt_tu_from:"))) {
    return true;
  }
  return false;
}

bool typeContainsFixedArrayRec(llvm::StringRef rawType, const HirProgram &prog,
                               std::set<std::string> &visiting) {
  std::string s = stripNullish(rawType);
  std::string elem;
  uint32_t n = 0;
  if (parseFixedArrayType(s, elem, n)) return true;
  const HirTypeDecl *td = prog.findType(s);
  if (!td || (td->kind != "value" && td->kind != "component")) return false;
  if (!visiting.insert(td->id).second) return false;
  bool found = false;
  for (const auto &f : td->fields) {
    if (f.isStatic) continue;
    if (typeContainsFixedArrayRec(f.type, prog, visiting)) {
      found = true;
      break;
    }
  }
  visiting.erase(td->id);
  return found;
}

bool typeContainsFixedArray(llvm::StringRef rawType, const HirProgram &prog) {
  std::set<std::string> visiting;
  return typeContainsFixedArrayRec(rawType, prog, visiting);
}

int32_t builtinFieldIndex(llvm::StringRef ownerTy, llvm::StringRef fieldName) {
  if (ownerTy == "Vec2f" || ownerTy == "Vec3f" || ownerTy == "Vec4f" ||
      ownerTy == "Quatf" || ownerTy == "Vec2fx" || ownerTy == "Vec3fx") {
    if (fieldName == "x") return 0;
    if (fieldName == "y") return 1;
    if (fieldName == "z") return 2;
    if (fieldName == "w") return 3;
  }
  if (ownerTy == "Mat4f") {
    if (fieldName == "c0") return 0;
    if (fieldName == "c1") return 1;
    if (fieldName == "c2") return 2;
    if (fieldName == "c3") return 3;
  }
  return 0;
}

std::string lookupSubFieldType(const HirProgram &prog, llvm::StringRef ownerTy,
                               llvm::StringRef fieldName, int32_t &idxOut) {
  if (ownerTy == "Vec2f" || ownerTy == "Vec3f" || ownerTy == "Vec4f" || ownerTy == "Quatf") {
    idxOut = builtinFieldIndex(ownerTy, fieldName);
    return "f32";
  }
  if (ownerTy == "Vec2fx" || ownerTy == "Vec3fx") {
    idxOut = builtinFieldIndex(ownerTy, fieldName);
    return "i32";
  }
  if (ownerTy == "Mat4f") {
    idxOut = builtinFieldIndex(ownerTy, fieldName);
    return "Vec4f";
  }
  if (const HirTypeDecl *td = prog.findType(ownerTy)) {
    for (const auto &f : td->fields) {
      if (f.name == fieldName) { idxOut = f.index; return f.type; }
    }
  }
  idxOut = 0;
  return "u32";
}

std::unique_ptr<HirExpr> mkVtLeafGet(const HirProgram &prog, std::unique_ptr<HirExpr> base,
                                     llvm::StringRef baseTy, llvm::StringRef leafPath,
                                     const HirSpan &sp) {
  llvm::StringRef cur = leafPath;
  if (cur.starts_with(".")) cur = cur.drop_front(1);
  std::string curTy = stripNullish(baseTy);
  std::unique_ptr<HirExpr> expr = std::move(base);
  while (!cur.empty()) {
    auto [seg, rest] = cur.split('.');
    int32_t idx = 0;
    std::string nextTy = lookupSubFieldType(prog, curTy, seg, idx);
    expr = mkVtPropGet(std::move(expr), curTy, seg.str(), idx, nextTy, sp);
    curTy = stripNullish(nextTy);
    cur = rest;
  }
  return expr;
}

bool exprMutatesLocal(const HirExpr *e, llvm::StringRef varName) {
  if (!e) return false;
  if ((e->kind == "assign" || e->kind == "update") && e->left &&
      e->left->kind == "local" && e->left->name == varName) {
    return true;
  }
  if (exprMutatesLocal(e->left.get(), varName) || exprMutatesLocal(e->right.get(), varName) ||
      exprMutatesLocal(e->cond.get(), varName) || exprMutatesLocal(e->thenExpr.get(), varName) ||
      exprMutatesLocal(e->elseExpr.get(), varName) || exprMutatesLocal(e->receiver.get(), varName)) {
    return true;
  }
  for (const auto &a : e->args) if (exprMutatesLocal(a.get(), varName)) return true;
  for (const auto &p : e->props) if (exprMutatesLocal(p.value.get(), varName)) return true;
  return false;
}

bool stmtsMutateVar(const std::vector<HirStmt> &stmts, llvm::StringRef varName) {
  for (const auto &s : stmts) {
    if (s.kind == "var" && s.name == varName) continue; // shadows outer var
    if (exprMutatesLocal(s.expr.get(), varName) || exprMutatesLocal(s.cond.get(), varName) ||
        exprMutatesLocal(s.update.get(), varName)) {
      return true;
    }
    if (s.init && (exprMutatesLocal(s.init->expr.get(), varName) ||
                   exprMutatesLocal(s.init->cond.get(), varName) ||
                   exprMutatesLocal(s.init->update.get(), varName))) {
      return true;
    }
    if (stmtsMutateVar(s.thenStmts, varName) || stmtsMutateVar(s.elseStmts, varName) ||
        stmtsMutateVar(s.body, varName) || stmtsMutateVar(s.catchBody, varName) ||
        stmtsMutateVar(s.finallyBody, varName)) {
      return true;
    }
    for (const auto &c : s.cases) {
      if (exprMutatesLocal(c.test.get(), varName) || stmtsMutateVar(c.body, varName)) return true;
    }
  }
  return false;
}

bool stmtsAlwaysExit(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    if (s.kind == "return" || s.kind == "throw" || s.kind == "break" ||
        s.kind == "continue" || s.kind == "coro_trap") {
      return true;
    }
    if (s.kind == "block" && stmtsAlwaysExit(s.body)) return true;
    if (s.kind == "if" && !s.elseStmts.empty() &&
        stmtsAlwaysExit(s.thenStmts) && stmtsAlwaysExit(s.elseStmts)) {
      return true;
    }
  }
  return false;
}

struct ValueTypesRewriter {
  HirProgram &prog;
  ValueTypesModuleInfo &info;
  std::vector<HirDiagnostic> &diags;
  std::vector<HirFunction> helpers;
  std::set<std::string> createdHelpers;
  std::map<std::string, std::string> varOrigTypes;
  std::map<std::string, std::pair<const TaggedUnionLayoutMeta *, const TaggedUnionVariantMeta *>> narrowed;
  int32_t nextExtraTypeId = 4000;

  void ensureFxVecType(llvm::StringRef name) {
    if (prog.findType(name)) return;
    HirTypeDecl td;
    td.id = name.str();
    td.name = name.str();
    td.kind = "value";
    td.numericTypeId = nextExtraTypeId++;
    td.fields.push_back({"x", "i32", 0, true, false, false, nullptr});
    td.fields.push_back({"y", "i32", 1, true, false, false, nullptr});
    if (name == "Vec3fx") {
      td.fields.push_back({"z", "i32", 2, true, false, false, nullptr});
    }
    prog.types.push_back(std::move(td));
    prog.buildIndexes();
  }

  std::string ensureFaGetHelper(const std::string &origElemTy, uint32_t n, const std::string &rawIdxTy,
                                const HirSpan &sp) {
    std::string idxTy = normalizeIdxTyForFa(rawIdxTy);
    std::string loweredElem = rewriteTypeStrForLower(origElemTy, info);
    std::string key = fixedArrayHelperKey(origElemTy, n, idxTy);
    std::string fnId = "vt_fa_get:" + key;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__fa_get_" + key;
    hf.kind = "function"; hf.returnType = loweredElem; hf.span = sp;
    hf.params.push_back({"a", "Array<" + loweredElem + ">", false, false, -1, nullptr});
    hf.params.push_back({"i", idxTy, false, false, -1, nullptr});
    hf.body.push_back(makeFaBoundsGuard(idxTy, n, sp));
    auto get = std::make_unique<HirExpr>();
    get->kind = "elem_get"; get->type = loweredElem; get->span = sp;
    get->receiver = mkVtLocal("a", "Array<" + loweredElem + ">", sp);
    get->args.push_back((idxTy == "i32" || idxTy == "u32")
                            ? mkVtLocal("i", idxTy, sp)
                            : mkVtConv("i32", "wrap", mkVtLocal("i", idxTy, sp), sp));
    hf.body.push_back(mkVtReturn(std::move(get), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureFaSetHelper(const std::string &origElemTy, uint32_t n, const std::string &rawIdxTy,
                                const HirSpan &sp) {
    std::string idxTy = normalizeIdxTyForFa(rawIdxTy);
    std::string loweredElem = rewriteTypeStrForLower(origElemTy, info);
    std::string key = fixedArrayHelperKey(origElemTy, n, idxTy);
    std::string fnId = "vt_fa_set:" + key;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__fa_set_" + key;
    hf.kind = "function"; hf.returnType = loweredElem; hf.span = sp;
    hf.params.push_back({"a", "Array<" + loweredElem + ">", false, false, -1, nullptr});
    hf.params.push_back({"i", idxTy, false, false, -1, nullptr});
    hf.params.push_back({"v", loweredElem, false, false, -1, nullptr});
    hf.body.push_back(makeFaBoundsGuard(idxTy, n, sp));
    auto set = std::make_unique<HirExpr>();
    set->kind = "elem_set"; set->op = "="; set->type = loweredElem; set->span = sp;
    set->receiver = mkVtLocal("a", "Array<" + loweredElem + ">", sp);
    set->args.push_back((idxTy == "i32" || idxTy == "u32")
                            ? mkVtLocal("i", idxTy, sp)
                            : mkVtConv("i32", "wrap", mkVtLocal("i", idxTy, sp), sp));
    set->args.push_back(mkVtLocal("v", loweredElem, sp));
    HirStmt es; es.kind = "expr"; es.expr = std::move(set); es.span = sp;
    hf.body.push_back(std::move(es));
    hf.body.push_back(mkVtReturn(mkVtLocal("v", loweredElem, sp), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureFaCloneHelper(const std::string &origElemTy, uint32_t n, const HirSpan &sp) {
    std::string loweredElem = rewriteTypeStrForLower(origElemTy, info);
    std::string arrTy = "Array<" + loweredElem + ">";
    std::string key = sanitizeVtId(origElemTy) + "_" + std::to_string(n);
    std::string fnId = "vt_fa_clone:" + key;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__fa_clone_" + key;
    hf.kind = "function"; hf.returnType = arrTy; hf.span = sp;
    hf.params.push_back({"src", arrTy, false, false, -1, nullptr});

    auto emptyArr = std::make_unique<HirExpr>();
    emptyArr->kind = "array_lit"; emptyArr->type = arrTy; emptyArr->span = sp;
    hf.body.push_back(mkVtVar("dst", arrTy, true, std::move(emptyArr), sp));
    hf.body.push_back(mkVtVar("i", "i32", true, mkVtInt("i32", 0, sp), sp));

    HirStmt loop; loop.kind = "while"; loop.span = sp;
    loop.cond = mkVtBin("<", "bool", mkVtLocal("i", "i32", sp), mkVtInt("i32", n, sp), sp);
    auto eg = std::make_unique<HirExpr>();
    eg->kind = "elem_get"; eg->type = loweredElem; eg->span = sp;
    eg->receiver = mkVtLocal("src", arrTy, sp);
    eg->args.push_back(mkVtLocal("i", "i32", sp));
    auto clonedElem = cloneValueExprIfNeeded(std::move(eg), origElemTy, sp, /*force=*/true);
    auto push = std::make_unique<HirExpr>();
    push->kind = "arr_op"; push->op = "push"; push->type = "u32"; push->span = sp;
    push->receiver = mkVtLocal("dst", arrTy, sp);
    push->args.push_back(std::move(clonedElem));
    HirStmt ps; ps.kind = "expr"; ps.expr = std::move(push); ps.span = sp;
    loop.body.push_back(std::move(ps));
    auto inc = std::make_unique<HirExpr>();
    inc->kind = "assign"; inc->op = "="; inc->type = "i32"; inc->span = sp;
    inc->left = mkVtLocal("i", "i32", sp);
    inc->right = mkVtBin("+", "i32", mkVtLocal("i", "i32", sp), mkVtInt("i32", 1, sp), sp);
    HirStmt is; is.kind = "expr"; is.expr = std::move(inc); is.span = sp;
    loop.body.push_back(std::move(is));

    hf.body.push_back(std::move(loop));
    hf.body.push_back(mkVtReturn(mkVtLocal("dst", arrTy, sp), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureValueCloneHelper(const HirTypeDecl &td, const HirSpan &sp) {
    std::string key = sanitizeVtId(td.name);
    std::string fnId = "vt_val_clone:" + td.id;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__val_clone_" + key;
    hf.kind = "function"; hf.returnType = td.id; hf.span = sp;
    hf.params.push_back({"src", td.id, false, false, -1, nullptr});

    auto lit = std::make_unique<HirExpr>();
    lit->kind = "object_lit"; lit->type = td.id; lit->span = sp;
    for (const auto &f : td.fields) {
      if (f.isStatic) continue;
      std::string loweredFty = rewriteTypeStrForLower(f.type, info);
      auto rd = mkVtPropGet(mkVtLocal("src", td.id, sp), td.id, f.name, f.index, loweredFty, sp);
      lit->props.push_back({f.name, cloneValueExprIfNeeded(std::move(rd), f.type, sp, /*force=*/true), false});
    }
    hf.body.push_back(mkVtReturn(std::move(lit), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::unique_ptr<HirExpr> cloneValueExprIfNeeded(std::unique_ptr<HirExpr> expr,
                                                  llvm::StringRef origTy,
                                                  const HirSpan &sp,
                                                  bool force = false) {
    if (!expr) return expr;
    if (!force && isFreshValueExpr(expr.get())) return expr;
    std::string s = stripNullish(origTy);
    std::string elem;
    uint32_t n = 0;
    if (parseFixedArrayType(s, elem, n)) {
      std::string loweredArr = "Array<" + rewriteTypeStrForLower(elem, info) + ">";
      std::string fnId = ensureFaCloneHelper(elem, n, sp);
      std::vector<std::unique_ptr<HirExpr>> args;
      args.push_back(std::move(expr));
      return mkVtCall(fnId, "__fa_clone", loweredArr, std::move(args), sp);
    }
    if (const HirTypeDecl *td = prog.findType(s)) {
      if ((td->kind == "value" || td->kind == "component") && typeContainsFixedArray(s, prog)) {
        std::string fnId = ensureValueCloneHelper(*td, sp);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(expr));
        return mkVtCall(fnId, "__val_clone", td->id, std::move(args), sp);
      }
    }
    return expr;
  }

  std::string ensureTuFromHelper(const TaggedUnionLayoutMeta &u, const TaggedUnionVariantMeta &vm,
                                 const HirSpan &sp) {
    std::string fnId = "vt_tu_from:" + u.synthTypeName + ":" + sanitizeVtId(vm.variantTypeName);
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__tu_from_" + u.synthTypeName + "_" + sanitizeVtId(vm.variantTypeName);
    hf.kind = "function"; hf.returnType = u.synthTypeId; hf.span = sp;
    hf.params.push_back({"v", vm.variantTypeId, false, false, -1, nullptr});

    const HirTypeDecl *vtd = prog.findType(vm.variantTypeId);
    auto lit = std::make_unique<HirExpr>();
    lit->kind = "object_lit"; lit->type = u.synthTypeId; lit->span = sp;
    lit->props.push_back({"__tag", mkVtInt(u.tagType, vm.tagValue, sp), false});

    std::map<int32_t, std::unique_ptr<HirExpr>> slotInits;
    for (size_t fi = 0; fi < vm.fieldToSlot.size(); ++fi) {
      const std::string &fname = vm.fieldToSlot[fi].first;
      const std::string &fty = vm.fieldTypes[fi];
      int32_t srcIdx = 0;
      if (vtd) {
        for (const auto &df : vtd->fields) {
          if (df.name == fname) { srcIdx = df.index; break; }
        }
      }
      if (fi < vm.fieldLeaves.size()) {
        for (const auto &lf : vm.fieldLeaves[fi]) {
          auto baseRd = mkVtPropGet(mkVtLocal("v", vm.variantTypeId, sp), vm.variantTypeId, fname, srcIdx, fty, sp);
          auto leafRd = mkVtLeafGet(prog, std::move(baseRd), fty, lf.path, sp);
          slotInits[lf.slotIdx] = packScalarToWord(std::move(leafRd), lf.leafType, u.slotTypes[lf.slotIdx], sp);
        }
      }
    }
    for (size_t si = 1; si < u.slotTypes.size(); ++si) {
      auto it = slotInits.find(static_cast<int32_t>(si));
      lit->props.push_back({"__w" + std::to_string(si),
                            it != slotInits.end() ? std::move(it->second) : mkVtInt(u.slotTypes[si], 0, sp),
                            false});
    }
    hf.body.push_back(mkVtReturn(std::move(lit), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureTuDiscStrHelper(const TaggedUnionLayoutMeta &u, const HirSpan &sp) {
    std::string fnId = "vt_tu_disc_str:" + u.synthTypeName;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__tu_disc_str_" + u.synthTypeName;
    hf.kind = "function"; hf.returnType = "string"; hf.span = sp;
    hf.params.push_back({"u", u.synthTypeId, false, false, -1, nullptr});

    HirStmt sw; sw.kind = "switch"; sw.span = sp;
    sw.expr = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId, "__tag", 0, u.tagType, sp);
    for (const auto &vm : u.variants) {
      HirSwitchCase sc; sc.test = mkVtInt(u.tagType, vm.tagValue, sp); sc.span = sp;
      sc.body.push_back(mkVtReturn(mkVtStr(vm.name, sp), sp));
      sw.cases.push_back(std::move(sc));
    }
    hf.body.push_back(std::move(sw));
    hf.body.push_back(mkVtReturn(mkVtStr("", sp), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::unique_ptr<HirExpr> reconstructFieldFromLeaves(const TaggedUnionLayoutMeta &u,
                                                      const std::vector<TaggedUnionLeafSlot> &leaves,
                                                      size_t &cursor,
                                                      llvm::StringRef fieldType,
                                                      std::vector<HirStmt> &preamble,
                                                      const HirSpan &sp) {
    std::string t = stripNullish(fieldType);
    if (t == "Vec2f") {
      std::vector<std::unique_ptr<HirExpr>> a;
      for (int i = 0; i < 2; ++i) {
        const auto &lf = leaves[cursor++];
        auto w = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                             "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
        a.push_back(unpackWordToScalar(std::move(w), u.slotTypes[lf.slotIdx], "f32", sp));
      }
      return mkVtVecOp("vec2f", "Vec2f", std::move(a), sp);
    }
    if (t == "Vec3f") {
      std::vector<std::unique_ptr<HirExpr>> a;
      for (int i = 0; i < 3; ++i) {
        const auto &lf = leaves[cursor++];
        auto w = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                             "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
        a.push_back(unpackWordToScalar(std::move(w), u.slotTypes[lf.slotIdx], "f32", sp));
      }
      return mkVtVecOp("vec3f", "Vec3f", std::move(a), sp);
    }
    if (t == "Vec4f") {
      std::vector<std::unique_ptr<HirExpr>> a;
      for (int i = 0; i < 4; ++i) {
        const auto &lf = leaves[cursor++];
        auto w = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                             "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
        a.push_back(unpackWordToScalar(std::move(w), u.slotTypes[lf.slotIdx], "f32", sp));
      }
      return mkVtVecOp("vec4f", "Vec4f", std::move(a), sp);
    }
    if (t == "Quatf") {
      const char *names[4] = {"__qx", "__qy", "__qz", "__qw"};
      for (int i = 0; i < 4; ++i) {
        const auto &lf = leaves[cursor++];
        auto w = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                             "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
        preamble.push_back(mkVtVar(names[i], "f32", false,
                                   unpackWordToScalar(std::move(w), u.slotTypes[lf.slotIdx], "f32", sp), sp));
      }
      auto sq = mkVtBin("+", "f32",
                        mkVtBin("+", "f32",
                                mkVtBin("*", "f32", mkVtLocal("__qx", "f32", sp), mkVtLocal("__qx", "f32", sp), sp),
                                mkVtBin("*", "f32", mkVtLocal("__qy", "f32", sp), mkVtLocal("__qy", "f32", sp), sp), sp),
                        mkVtBin("*", "f32", mkVtLocal("__qz", "f32", sp), mkVtLocal("__qz", "f32", sp), sp), sp);
      preamble.push_back(mkVtVar("__qs", "f32", false,
                                 mkVtMath1("fround", "f32",
                                           mkVtMath1("sqrt", "f64", mkVtConv("f64", "checked", std::move(sq), sp), sp), sp), sp));
      HirStmt ifPos; ifPos.kind = "if"; ifPos.span = sp;
      ifPos.cond = mkVtBin(">", "bool", mkVtLocal("__qs", "f32", sp), mkVtFloat("f32", "0.0", sp), sp);
      ifPos.thenStmts.push_back(mkVtVar("__qinv", "f32", false,
                                        mkVtBin("/", "f32", mkVtFloat("f32", "1.0", sp), mkVtLocal("__qs", "f32", sp), sp), sp));
      ifPos.thenStmts.push_back(mkVtVar("__qang", "f32", false,
                                        mkVtMath1("fround", "f32",
                                                  mkVtBin("*", "f64", mkVtFloat("f64", "2.0", sp),
                                                          mkVtMath2("atan2", "f64",
                                                                    mkVtConv("f64", "checked", mkVtLocal("__qs", "f32", sp), sp),
                                                                    mkVtConv("f64", "checked", mkVtLocal("__qw", "f32", sp), sp), sp), sp), sp), sp));
      std::vector<std::unique_ptr<HirExpr>> axArgs;
      axArgs.push_back(mkVtBin("*", "f32", mkVtLocal("__qx", "f32", sp), mkVtLocal("__qinv", "f32", sp), sp));
      axArgs.push_back(mkVtBin("*", "f32", mkVtLocal("__qy", "f32", sp), mkVtLocal("__qinv", "f32", sp), sp));
      axArgs.push_back(mkVtBin("*", "f32", mkVtLocal("__qz", "f32", sp), mkVtLocal("__qinv", "f32", sp), sp));
      std::vector<std::unique_ptr<HirExpr>> qArgs;
      qArgs.push_back(mkVtVecOp("vec3f", "Vec3f", std::move(axArgs), sp));
      qArgs.push_back(mkVtLocal("__qang", "f32", sp));
      ifPos.thenStmts.push_back(mkVtReturn(mkVtVecOp("quatfFromAxisAngle", "Quatf", std::move(qArgs), sp), sp));
      preamble.push_back(std::move(ifPos));
      return mkVtVecOp("quatfIdentity", "Quatf", {}, sp);
    }
    if (t == "Mat4f") {
      cursor += 16;
      addVtLowerDiag(diags, "r01-value-nonvalue",
                     "Mat4f field extraction from @value tagged union '" + u.unionName +
                         "' requires a runtime 16-float Mat4f constructor (not present in vec-math v2)",
                     sp);
      return mkVtVecOp("mat4fIdentity", "Mat4f", {}, sp);
    }
    if (t == "Vec2fx" || t == "Vec3fx") {
      ensureFxVecType(t);
      auto obj = std::make_unique<HirExpr>();
      obj->kind = "object_lit"; obj->type = t; obj->span = sp;
      const char *comps[3] = {"x", "y", "z"};
      int count = (t == "Vec3fx") ? 3 : 2;
      for (int i = 0; i < count; ++i) {
        const auto &lf = leaves[cursor++];
        auto w = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                             "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
        obj->props.push_back({comps[i], unpackWordToScalar(std::move(w), u.slotTypes[lf.slotIdx], "i32", sp), false});
      }
      return obj;
    }
    if (const HirTypeDecl *td = prog.findType(t)) {
      if (td->kind == "value" || td->kind == "component") {
        auto obj = std::make_unique<HirExpr>();
        obj->kind = "object_lit"; obj->type = td->id; obj->span = sp;
        for (const auto &f : td->fields) {
          if (f.isStatic) continue;
          obj->props.push_back({f.name, reconstructFieldFromLeaves(u, leaves, cursor, f.type, preamble, sp), false});
        }
        return obj;
      }
    }
    const auto &lf = leaves[cursor++];
    auto w = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                         "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
    return unpackWordToScalar(std::move(w), u.slotTypes[lf.slotIdx], t, sp);
  }

  std::string ensureTuGetHelper(const TaggedUnionLayoutMeta &u, const TaggedUnionVariantMeta &vm,
                                const std::string &fieldName, const std::string &fieldType,
                                size_t fieldIdx, const HirSpan &sp) {
    std::string fnId = "vt_tu_get:" + u.synthTypeName + ":" + sanitizeVtId(vm.variantTypeName) + ":" + fieldName;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__tu_get_" + u.synthTypeName + "_" + sanitizeVtId(vm.variantTypeName) + "_" + fieldName;
    hf.kind = "function";
    std::string retTy = fieldType;
    if (retTy == "fx32") retTy = "i32";
    else if (retTy == "fx64") retTy = "i64";
    hf.returnType = retTy;
    hf.span = sp;
    hf.params.push_back({"u", u.synthTypeId, false, false, -1, nullptr});

    HirStmt g; g.kind = "if"; g.span = sp;
    g.cond = mkVtBin("!==", "bool",
                     mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId, "__tag", 0, u.tagType, sp),
                     mkVtInt(u.tagType, vm.tagValue, sp), sp);
    HirStmt trap; trap.kind = "coro_trap"; trap.envSlot = 13; trap.span = sp;
    g.thenStmts.push_back(std::move(trap));
    hf.body.push_back(std::move(g));

    size_t cursor = 0;
    auto val = reconstructFieldFromLeaves(u, vm.fieldLeaves[fieldIdx], cursor, fieldType, hf.body, sp);
    hf.body.push_back(mkVtReturn(std::move(val), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureTuEqHelper(const TaggedUnionLayoutMeta &u, const HirSpan &sp) {
    std::string fnId = "vt_tu_eq:" + u.synthTypeName;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__tu_eq_" + u.synthTypeName;
    hf.kind = "function"; hf.returnType = "bool"; hf.span = sp;
    hf.params.push_back({"a", u.synthTypeId, false, false, -1, nullptr});
    hf.params.push_back({"b", u.synthTypeId, false, false, -1, nullptr});

    HirStmt tagChk; tagChk.kind = "if"; tagChk.span = sp;
    tagChk.cond = mkVtBin("!==", "bool",
                          mkVtPropGet(mkVtLocal("a", u.synthTypeId, sp), u.synthTypeId, "__tag", 0, u.tagType, sp),
                          mkVtPropGet(mkVtLocal("b", u.synthTypeId, sp), u.synthTypeId, "__tag", 0, u.tagType, sp), sp);
    tagChk.thenStmts.push_back(mkVtReturn(mkVtBool(false, sp), sp));
    hf.body.push_back(std::move(tagChk));

    HirStmt sw; sw.kind = "switch"; sw.span = sp;
    sw.expr = mkVtPropGet(mkVtLocal("a", u.synthTypeId, sp), u.synthTypeId, "__tag", 0, u.tagType, sp);
    for (const auto &vm : u.variants) {
      HirSwitchCase sc; sc.test = mkVtInt(u.tagType, vm.tagValue, sp); sc.span = sp;
      std::unique_ptr<HirExpr> acc;
      for (const auto &leaves : vm.fieldLeaves) {
        for (const auto &lf : leaves) {
          auto wa = mkVtPropGet(mkVtLocal("a", u.synthTypeId, sp), u.synthTypeId,
                                "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
          auto wb = mkVtPropGet(mkVtLocal("b", u.synthTypeId, sp), u.synthTypeId,
                                "__w" + std::to_string(lf.slotIdx), lf.slotIdx, u.slotTypes[lf.slotIdx], sp);
          std::unique_ptr<HirExpr> eqExpr = (lf.leafType == "f16" || lf.leafType == "f32" ||
                                             lf.leafType == "f64" || lf.leafType == "number")
              ? mkVtBin("===", "bool", unpackWordToScalar(std::move(wa), u.slotTypes[lf.slotIdx], lf.leafType, sp),
                        unpackWordToScalar(std::move(wb), u.slotTypes[lf.slotIdx], lf.leafType, sp), sp)
              : mkVtBin("===", "bool", std::move(wa), std::move(wb), sp);
          acc = acc ? mkVtBin("&&", "bool", std::move(acc), std::move(eqExpr), sp) : std::move(eqExpr);
        }
      }
      sc.body.push_back(mkVtReturn(acc ? std::move(acc) : mkVtBool(true, sp), sp));
      sw.cases.push_back(std::move(sc));
    }
    hf.body.push_back(std::move(sw));
    hf.body.push_back(mkVtReturn(mkVtBool(false, sp), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::unique_ptr<HirExpr> coerceToUnionIfNeeded(std::unique_ptr<HirExpr> expr,
                                                 llvm::StringRef origExprType,
                                                 llvm::StringRef targetOrigType,
                                                 const HirSpan &sp) {
    if (!expr) return expr;
    const auto *u = findUnionByTypeStr(targetOrigType, info);
    if (!u) return expr;
    if (expr->kind == "object_lit" && !expr->props.empty() && expr->props[0].key == "__tag") {
      return expr;
    }
    if (expr->kind == "local") {
      // A local declared as this tagged union is already lowered to u->synthTypeId
      // even when the frontend narrowed expr->type to a specific variant.
      auto oit = varOrigTypes.find(expr->name);
      if (oit != varOrigTypes.end() && findUnionByTypeStr(oit->second, info) == u) {
        return expr;
      }
    }
    if (expr->type == u->synthTypeId) {
      return expr;
    }
    const TaggedUnionVariantMeta *vmPtr = nullptr;
    auto vit = u->variantByTypeId.find(stripNullish(origExprType));
    if (vit != u->variantByTypeId.end()) {
      vmPtr = &u->variants[vit->second];
    } else if (expr->kind == "object_lit") {
      for (const auto &p : expr->props) {
        if (p.key != u->discriminantField || !p.value) continue;
        if (p.value->kind == "str_lit") {
          auto nit = u->variantByName.find(p.value->strVal);
          if (nit != u->variantByName.end()) vmPtr = &u->variants[nit->second];
        } else if (p.value->kind == "int_lit") {
          auto tit = u->variantByTag.find(static_cast<int32_t>(parseInt64Val(p.value->intVal)));
          if (tit != u->variantByTag.end()) vmPtr = &u->variants[tit->second];
        }
        break;
      }
    }
    if (!vmPtr) return expr;
    const auto &vm = *vmPtr;
    if (expr->kind == "object_lit") {
      auto tu = std::make_unique<HirExpr>();
      tu->kind = "object_lit"; tu->type = u->synthTypeId; tu->span = sp;
      tu->props.push_back({"__tag", mkVtInt(u->tagType, vm.tagValue, sp), false});
      std::map<int32_t, std::unique_ptr<HirExpr>> slotInits;
      for (auto &p : expr->props) {
        if (p.key == u->discriminantField) continue;
        for (size_t fi = 0; fi < vm.fieldToSlot.size(); ++fi) {
          if (vm.fieldToSlot[fi].first == p.key) {
            const auto &leaves = vm.fieldLeaves[fi];
            if (leaves.size() == 1 && leaves[0].path.empty()) {
              slotInits[leaves[0].slotIdx] = packScalarToWord(std::move(p.value), leaves[0].leafType, u->slotTypes[leaves[0].slotIdx], sp);
            } else {
              // Composite field: delegate through synthesized __tu_from helper via object_lit if complex.
              tu = nullptr;
            }
            break;
          }
        }
        if (!tu) break;
      }
      if (tu) {
        for (size_t si = 1; si < u->slotTypes.size(); ++si) {
          auto it = slotInits.find(static_cast<int32_t>(si));
          tu->props.push_back({"__w" + std::to_string(si),
                               it != slotInits.end() ? std::move(it->second) : mkVtInt(u->slotTypes[si], 0, sp),
                               false});
        }
        return tu;
      }
      // Composite field inside object_lit: tag as variant type and convert via __tu_from.
      expr->type = vm.variantTypeId;
    }
    std::string fnId = ensureTuFromHelper(*u, vm, sp);
    std::vector<std::unique_ptr<HirExpr>> args;
    args.push_back(std::move(expr));
    return mkVtCall(fnId, "__tu_from_" + u->synthTypeName, u->synthTypeId, std::move(args), sp);
  }

  std::string ensureFaAllocHelper(const std::string &origElemTy, uint32_t n, const HirSpan &sp) {
    std::string loweredElem = rewriteTypeStrForLower(origElemTy, info);
    std::string arrTy = "Array<" + loweredElem + ">";
    std::string key = sanitizeVtId(origElemTy) + "_" + std::to_string(n);
    std::string fnId = "vt_fa_alloc:" + key;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId;
    hf.name = "__fa_alloc_" + key;
    hf.kind = "function";
    hf.returnType = arrTy;
    hf.span = sp;

    auto emptyArr = std::make_unique<HirExpr>();
    emptyArr->kind = "array_lit"; emptyArr->type = arrTy; emptyArr->span = sp;
    hf.body.push_back(mkVtVar("a", arrTy, true, std::move(emptyArr), sp));
    hf.body.push_back(mkVtVar("i", "i32", true, mkVtInt("i32", 0, sp), sp));

    HirStmt loop; loop.kind = "while"; loop.span = sp;
    loop.cond = mkVtBin("<", "bool", mkVtLocal("i", "i32", sp), mkVtInt("i32", n, sp), sp);
    auto push = std::make_unique<HirExpr>();
    push->kind = "arr_op"; push->op = "push"; push->type = "u32";
    push->receiver = mkVtLocal("a", arrTy, sp);
    push->args.push_back(makeVtZeroValueExpr(origElemTy, sp));
    push->span = sp;
    HirStmt ps; ps.kind = "expr"; ps.expr = std::move(push); ps.span = sp;
    loop.body.push_back(std::move(ps));
    auto inc = std::make_unique<HirExpr>();
    inc->kind = "assign"; inc->op = "="; inc->type = "i32";
    inc->left = mkVtLocal("i", "i32", sp);
    inc->right = mkVtBin("+", "i32", mkVtLocal("i", "i32", sp), mkVtInt("i32", 1, sp), sp);
    inc->span = sp;
    HirStmt is; is.kind = "expr"; is.expr = std::move(inc); is.span = sp;
    loop.body.push_back(std::move(is));
    hf.body.push_back(std::move(loop));
    hf.body.push_back(mkVtReturn(mkVtLocal("a", arrTy, sp), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::unique_ptr<HirExpr> makeFaZeroInitExpr(const std::string &origElemTy, uint32_t n,
                                              const HirSpan &sp) {
    std::string loweredElem = rewriteTypeStrForLower(origElemTy, info);
    std::string arrTy = "Array<" + loweredElem + ">";
    if (n <= 32u) {
      auto lit = std::make_unique<HirExpr>();
      lit->kind = "array_lit"; lit->type = arrTy; lit->span = sp;
      lit->args.reserve(n);
      for (uint32_t i = 0; i < n; ++i) lit->args.push_back(makeVtZeroValueExpr(origElemTy, sp));
      return lit;
    }
    std::string fnId = ensureFaAllocHelper(origElemTy, n, sp);
    return mkVtCall(fnId, "__fa_alloc_" + sanitizeVtId(origElemTy) + "_" + std::to_string(n), arrTy,
                    {}, sp);
  }

  std::unique_ptr<HirExpr> makeVtZeroValueExpr(llvm::StringRef rawType, const HirSpan &sp) {
    std::string s = stripNullish(rawType);
    std::string elem;
    uint32_t n = 0;
    if (parseFixedArrayType(s, elem, n)) return makeFaZeroInitExpr(elem, n, sp);
    if (const auto *u = findUnionByTypeStr(s, info)) {
      auto lit = std::make_unique<HirExpr>();
      lit->kind = "object_lit"; lit->type = u->synthTypeId; lit->span = sp;
      lit->props.push_back({"__tag", mkVtInt(u->tagType, 0, sp), false});
      for (size_t si = 1; si < u->slotTypes.size(); ++si) {
        lit->props.push_back({"__w" + std::to_string(si), mkVtInt(u->slotTypes[si], 0, sp), false});
      }
      return lit;
    }
    if (s == "Vec2fx" || s == "Vec3fx") {
      ensureFxVecType(s);
      auto obj = std::make_unique<HirExpr>();
      obj->kind = "object_lit"; obj->type = s; obj->span = sp;
      obj->props.push_back({"x", mkVtInt("i32", 0, sp), false});
      obj->props.push_back({"y", mkVtInt("i32", 0, sp), false});
      if (s == "Vec3fx") obj->props.push_back({"z", mkVtInt("i32", 0, sp), false});
      return obj;
    }
    if (const HirTypeDecl *td = prog.findType(s)) {
      if (td->kind == "value" || td->kind == "component") {
        auto obj = std::make_unique<HirExpr>();
        obj->kind = "object_lit"; obj->type = td->id; obj->span = sp;
        for (const auto &f : td->fields) {
          if (!f.isStatic) obj->props.push_back({f.name, makeVtZeroValueExpr(f.type, sp), false});
        }
        return obj;
      }
    }
    return mkVtDefault(s, sp);
  }

  bool matchDiscriminantCond(const HirExpr *cond,
                             std::string &recvNameOut,
                             const TaggedUnionLayoutMeta *&uOut,
                             const TaggedUnionVariantMeta *&vmOut,
                             bool &isNegOut) const {
    if (!cond || cond->kind != "binary" || (cond->op != "===" && cond->op != "!==")) return false;
    if (!cond->left || !cond->right) return false;
    auto tryPair = [&](const HirExpr *propExpr, const HirExpr *litExpr) -> bool {
      if (!propExpr || propExpr->kind != "prop_get" || !propExpr->receiver ||
          propExpr->receiver->kind != "local") return false;
      const std::string &rname = propExpr->receiver->name;
      std::string origTy = propExpr->receiver->type;
      auto oit = varOrigTypes.find(rname);
      if (oit != varOrigTypes.end()) origTy = oit->second;
      const auto *u = findUnionByTypeStr(origTy, info);
      if (!u || propExpr->name != u->discriminantField) return false;
      const TaggedUnionVariantMeta *vm = nullptr;
      if (litExpr->kind == "str_lit") {
        auto nit = u->variantByName.find(litExpr->strVal);
        if (nit != u->variantByName.end()) vm = &u->variants[nit->second];
      } else if (litExpr->kind == "int_lit") {
        auto tit = u->variantByTag.find(static_cast<int32_t>(parseInt64Val(litExpr->intVal)));
        if (tit != u->variantByTag.end()) vm = &u->variants[tit->second];
      }
      if (!vm) return false;
      recvNameOut = rname;
      uOut = u;
      vmOut = vm;
      isNegOut = (cond->op == "!==");
      return true;
    };
    return tryPair(cond->left.get(), cond->right.get()) ||
           tryPair(cond->right.get(), cond->left.get());
  }

  static const TaggedUnionVariantMeta *complementVariant(const TaggedUnionLayoutMeta *u,
                                                         const TaggedUnionVariantMeta *vm) {
    if (!u || !vm || u->variants.size() != 2) return nullptr;
    for (const auto &cand : u->variants) {
      if (cand.tagValue != vm->tagValue) return &cand;
    }
    return nullptr;
  }

  std::string resolvePropFieldOrigType(const HirExpr *recv, llvm::StringRef fieldName) const {
    if (!recv) return "";
    std::string recvTy = stripNullish(recv->type);
    if (recv->kind == "local") {
      auto oit = varOrigTypes.find(recv->name);
      if (oit != varOrigTypes.end()) recvTy = stripNullish(oit->second);
    }
    if (const HirTypeDecl *td = prog.findType(recvTy)) {
      for (const auto &f : td->fields) {
        if (f.name == fieldName) return f.type;
      }
    }
    return "";
  }

  void rewriteExpr(std::unique_ptr<HirExpr> &e, const std::string &expectedOrigType = "") {
    if (!e) return;
    const HirSpan sp = e->span;

    if (((e->kind == "prop_get" && e->name == "length") ||
         (e->kind == "arr_op" && e->op == "length")) && e->receiver) {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(stripNullish(e->receiver->type), elem, n)) {
        e = mkVtU32(n, sp);
        return;
      }
    }

    if (e->kind == "elem_get" && e->receiver && !e->args.empty()) {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(stripNullish(e->receiver->type), elem, n)) {
        std::string rawIdxTy = e->args[0] ? e->args[0]->type : "i32";
        rewriteExpr(e->receiver);
        rewriteExpr(e->args[0]);
        auto idxArg = widenSub32Idx(std::move(e->args[0]), rawIdxTy, sp);
        std::string fnId = ensureFaGetHelper(elem, n, rawIdxTy, sp);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(std::move(idxArg));
        e = mkVtCall(fnId, "__fa_get", rewriteTypeStrForLower(elem, info), std::move(args), sp);
        return;
      }
    }

    if (e->kind == "elem_set" && e->receiver && e->args.size() >= 2) {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(stripNullish(e->receiver->type), elem, n)) {
        std::string rawIdxTy = e->args[0] ? e->args[0]->type : "i32";
        std::string origRhsTy = e->args[1] ? e->args[1]->type : "";
        rewriteExpr(e->receiver);
        rewriteExpr(e->args[0]);
        rewriteExpr(e->args[1], elem);
        auto idxArg = widenSub32Idx(std::move(e->args[0]), rawIdxTy, sp);
        std::string fnId = ensureFaSetHelper(elem, n, rawIdxTy, sp);
        std::string loweredElem = rewriteTypeStrForLower(elem, info);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(std::move(idxArg));
        if (!e->op.empty() && e->op != "=") {
          std::string getFn = ensureFaGetHelper(elem, n, rawIdxTy, sp);
          std::vector<std::unique_ptr<HirExpr>> ga;
          ga.push_back(cloneVtExpr(args[0].get()));
          ga.push_back(cloneVtExpr(args[1].get()));
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          args.push_back(mkVtBin(binOp, loweredElem, mkVtCall(getFn, "__fa_get", loweredElem, std::move(ga), sp),
                                 std::move(e->args[1]), sp));
        } else {
          auto rhs = coerceToUnionIfNeeded(std::move(e->args[1]), origRhsTy, elem, sp);
          rhs = cloneValueExprIfNeeded(std::move(rhs), elem, sp);
          args.push_back(std::move(rhs));
        }
        e = mkVtCall(fnId, "__fa_set", loweredElem, std::move(args), sp);
        return;
      }
    }

    if (e->kind == "binary" && (e->op == "===" || e->op == "!==") && e->left && e->right) {
      const auto *lu = findUnionByTypeStr(e->left->type, info);
      const auto *ru = findUnionByTypeStr(e->right->type, info);
      if (lu && ru && lu->synthTypeId == ru->synthTypeId) {
        rewriteExpr(e->left);
        rewriteExpr(e->right);
        std::string eqFn = ensureTuEqHelper(*lu, sp);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->left));
        args.push_back(std::move(e->right));
        auto call = mkVtCall(eqFn, "__tu_eq_" + lu->synthTypeName, "bool", std::move(args), sp);
        if (e->op == "!==") {
          auto neg = std::make_unique<HirExpr>();
          neg->kind = "unary"; neg->op = "!"; neg->type = "bool"; neg->left = std::move(call); neg->span = sp;
          e = std::move(neg);
        } else {
          e = std::move(call);
        }
        return;
      }
      auto tryCanonDiscEq = [&](std::unique_ptr<HirExpr> &propSide, std::unique_ptr<HirExpr> &litSide) -> bool {
        if (!propSide || propSide->kind != "prop_get" || !propSide->receiver || !litSide) return false;
        std::string recvTy = propSide->receiver->type;
        if (propSide->receiver->kind == "local") {
          auto oit = varOrigTypes.find(propSide->receiver->name);
          if (oit != varOrigTypes.end()) recvTy = oit->second;
        }
        const auto *u = findUnionByTypeStr(recvTy, info);
        if (!u || propSide->name != u->discriminantField) return false;
        int32_t tagVal = 0; bool matched = false;
        if (litSide->kind == "str_lit") {
          auto it = u->variantByName.find(litSide->strVal);
          if (it != u->variantByName.end()) { tagVal = u->variants[it->second].tagValue; matched = true; }
        } else if (litSide->kind == "int_lit") {
          tagVal = static_cast<int32_t>(parseInt64Val(litSide->intVal)); matched = true;
        }
        if (!matched) return false;
        rewriteExpr(propSide->receiver);
        propSide = mkVtPropGet(std::move(propSide->receiver), u->synthTypeId, "__tag", 0, u->tagType, sp);
        litSide = mkVtInt(u->tagType, tagVal, sp);
        return true;
      };
      if (tryCanonDiscEq(e->left, e->right) || tryCanonDiscEq(e->right, e->left)) {
        return;
      }
    }

    if (e->kind == "prop_get" && e->receiver) {
      if (e->receiver->kind == "local") {
        auto nit = narrowed.find(e->receiver->name);
        if (nit != narrowed.end()) {
          const auto *u = nit->second.first;
          const auto *vm = nit->second.second;
          if (e->name == u->discriminantField) {
            if (u->isStringDiscriminant) {
              std::string fnId = ensureTuDiscStrHelper(*u, sp);
              std::vector<std::unique_ptr<HirExpr>> args;
              args.push_back(mkVtLocal(e->receiver->name, u->synthTypeId, sp));
              e = mkVtCall(fnId, "__tu_disc_str_" + u->synthTypeName, "string", std::move(args), sp);
            } else {
              e = mkVtConv("i32", "wrap", mkVtPropGet(mkVtLocal(e->receiver->name, u->synthTypeId, sp),
                                                      u->synthTypeId, "__tag", 0, u->tagType, sp), sp);
            }
            return;
          }
          for (size_t fi = 0; fi < vm->fieldToSlot.size(); ++fi) {
            if (vm->fieldToSlot[fi].first == e->name) {
              std::string fnId = ensureTuGetHelper(*u, *vm, e->name, vm->fieldTypes[fi], fi, sp);
              std::vector<std::unique_ptr<HirExpr>> args;
              args.push_back(mkVtLocal(e->receiver->name, u->synthTypeId, sp));
              std::string retTy = vm->fieldTypes[fi];
              if (retTy == "fx32") retTy = "i32";
              else if (retTy == "fx64") retTy = "i64";
              e = mkVtCall(fnId, "__tu_get", retTy, std::move(args), sp);
              return;
            }
          }
        }
        auto oit = varOrigTypes.find(e->receiver->name);
        if (oit != varOrigTypes.end()) {
          if (const auto *u = findUnionByTypeStr(oit->second, info)) {
            if (e->name == u->discriminantField) {
              if (u->isStringDiscriminant) {
                std::string fnId = ensureTuDiscStrHelper(*u, sp);
                std::vector<std::unique_ptr<HirExpr>> args;
                args.push_back(mkVtLocal(e->receiver->name, u->synthTypeId, sp));
                e = mkVtCall(fnId, "__tu_disc_str_" + u->synthTypeName, "string", std::move(args), sp);
              } else {
                e = mkVtConv("i32", "wrap", mkVtPropGet(mkVtLocal(e->receiver->name, u->synthTypeId, sp),
                                                        u->synthTypeId, "__tag", 0, u->tagType, sp), sp);
              }
              return;
            }
          }
        }
      } else if (const auto *u = findUnionByTypeStr(e->receiver->type, info)) {
        if (e->name == u->discriminantField) {
          rewriteExpr(e->receiver);
          if (u->isStringDiscriminant) {
            std::string fnId = ensureTuDiscStrHelper(*u, sp);
            std::vector<std::unique_ptr<HirExpr>> args;
            args.push_back(std::move(e->receiver));
            e = mkVtCall(fnId, "__tu_disc_str_" + u->synthTypeName, "string", std::move(args), sp);
          } else {
            e = mkVtConv("i32", "wrap", mkVtPropGet(std::move(e->receiver), u->synthTypeId, "__tag", 0, u->tagType, sp), sp);
          }
          return;
        }
      }
    }

    if (e->kind == "array_lit" && !expectedOrigType.empty()) {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(stripNullish(expectedOrigType), elem, n)) {
        if (e->args.size() > n) {
          addVtLowerDiag(diags, "r01-d-integer-range",
                         "FixedArray literal has " + std::to_string(e->args.size()) +
                             " elements, exceeding bound " + std::to_string(n), sp);
        }
        for (auto &a : e->args) {
          std::string origAT = a ? a->type : "";
          rewriteExpr(a, elem);
          a = coerceToUnionIfNeeded(std::move(a), origAT, elem, sp);
          a = cloneValueExprIfNeeded(std::move(a), elem, sp);
        }
        while (e->args.size() < n) e->args.push_back(makeVtZeroValueExpr(elem, sp));
        e->type = "Array<" + rewriteTypeStrForLower(elem, info) + ">";
        return;
      }
    }

    if (e->kind == "call" && !e->target.empty()) {
      if (const HirFunction *callee = prog.findFunction(e->target)) {
        const bool skipClone = isVtHelperTarget(e->target);
        const llvm::StringRef targetRef(e->target);
        const bool isP4Method = targetRef.starts_with("p4:m_");
        const bool isP4BitSetBinOp = isP4Method && (targetRef.ends_with("_union_with") ||
                                                     targetRef.ends_with("_intersect_with") ||
                                                     targetRef.ends_with("_difference_with"));
        for (size_t i = 0; i < e->args.size() && i < callee->params.size(); ++i) {
          std::string pt = callee->params[i].type;
          std::string origArgTy = e->args[i] ? e->args[i]->type : "";
          rewriteExpr(e->args[i], pt);
          e->args[i] = coerceToUnionIfNeeded(std::move(e->args[i]), origArgTy, pt,
                                               e->args[i] ? e->args[i]->span : sp);
          // P4 container methods mutate receiver arg 0 in place and only read BitSet arg 1.
          if (!skipClone && !(isP4Method && i == 0) && !(isP4BitSetBinOp && i == 1)) {
            e->args[i] = cloneValueExprIfNeeded(std::move(e->args[i]), pt,
                                                e->args[i] ? e->args[i]->span : sp);
          }
        }
        e->type = rewriteTypeStrForLower(e->type, info);
        return;
      }
    }

    if (e->kind == "object_lit") {
      std::string origObjTy = stripNullish(e->type);
      const HirTypeDecl *td = prog.findType(origObjTy);
      for (auto &p : e->props) {
        std::string fOrigTy;
        if (td) {
          for (const auto &f : td->fields) {
            if (f.name == p.key) { fOrigTy = f.type; break; }
          }
        }
        std::string origValTy = p.value ? p.value->type : "";
        rewriteExpr(p.value, fOrigTy);
        if (!fOrigTy.empty()) {
          p.value = coerceToUnionIfNeeded(std::move(p.value), origValTy, fOrigTy, sp);
          p.value = cloneValueExprIfNeeded(std::move(p.value), fOrigTy, sp);
        }
      }
      if (td) {
        std::set<std::string> present;
        for (const auto &p : e->props) present.insert(p.key);
        for (const auto &f : td->fields) {
          if (f.isStatic || present.count(f.name)) continue;
          std::string elem; uint32_t n = 0;
          if (parseFixedArrayType(stripNullish(f.type), elem, n)) {
            e->props.push_back({f.name, makeFaZeroInitExpr(elem, n, sp), false});
          }
        }
      }
      e->type = rewriteTypeStrForLower(e->type, info);
      e->ownerType = rewriteTypeStrForLower(e->ownerType, info);
      return;
    }

    if (e->kind == "prop_set" && e->receiver && e->right) {
      std::string fOrigTy = resolvePropFieldOrigType(e->receiver.get(), e->name);
      if (fOrigTy.empty()) fOrigTy = e->type;
      std::string origRt = e->right->type;
      rewriteExpr(e->receiver);
      rewriteExpr(e->right, fOrigTy);
      e->right = coerceToUnionIfNeeded(std::move(e->right), origRt, fOrigTy, sp);
      e->right = cloneValueExprIfNeeded(std::move(e->right), fOrigTy, sp);
      e->type = rewriteTypeStrForLower(e->type, info);
      e->ownerType = rewriteTypeStrForLower(e->ownerType, info);
      return;
    }

    if (e->kind == "assign" && e->left && e->right) {
      std::string lt = e->left->type;
      if (e->left->kind == "local") {
        auto oit = varOrigTypes.find(e->left->name);
        if (oit != varOrigTypes.end()) lt = oit->second;
      }
      std::string origRt = e->right->type;
      rewriteExpr(e->left);
      rewriteExpr(e->right, lt);
      e->right = coerceToUnionIfNeeded(std::move(e->right), origRt, lt, sp);
      e->right = cloneValueExprIfNeeded(std::move(e->right), lt, sp);
      if (e->left->kind == "local") {
        narrowed.erase(e->left->name);
      }
      e->type = rewriteTypeStrForLower(e->type, info);
      e->ownerType = rewriteTypeStrForLower(e->ownerType, info);
      return;
    }

    if (e->kind == "update" && e->left && e->left->kind == "local") {
      narrowed.erase(e->left->name);
    }

    rewriteExpr(e->left);
    rewriteExpr(e->right);
    rewriteExpr(e->cond);
    {
      std::string origThenTy = e->thenExpr ? e->thenExpr->type : "";
      std::string origElseTy = e->elseExpr ? e->elseExpr->type : "";
      rewriteExpr(e->thenExpr, expectedOrigType);
      rewriteExpr(e->elseExpr, expectedOrigType);
      if (!expectedOrigType.empty()) {
        e->thenExpr = coerceToUnionIfNeeded(std::move(e->thenExpr), origThenTy, expectedOrigType, sp);
        e->elseExpr = coerceToUnionIfNeeded(std::move(e->elseExpr), origElseTy, expectedOrigType, sp);
      }
    }
    rewriteExpr(e->receiver);
    for (auto &a : e->args) {
      std::string origAT = a ? a->type : "";
      rewriteExpr(a);
      if (e->kind == "method_call") {
        a = cloneValueExprIfNeeded(std::move(a), origAT, sp);
      }
    }
    for (auto &p : e->props) rewriteExpr(p.value);
    if (e->kind == "local") {
      auto nit = narrowed.find(e->name);
      e->type = (nit != narrowed.end()) ? nit->second.first->synthTypeId : rewriteTypeStrForLower(e->type, info);
    } else {
      e->type = rewriteTypeStrForLower(e->type, info);
    }
    e->ownerType = rewriteTypeStrForLower(e->ownerType, info);
  }

  void rewriteScopedBlock(std::vector<HirStmt> &stmts, const std::string &fnOrigRetType) {
    auto savedVarTypes = varOrigTypes;
    auto savedNarrowed = narrowed;
    rewriteStmts(stmts, fnOrigRetType);
    varOrigTypes = std::move(savedVarTypes);
    narrowed = std::move(savedNarrowed);
  }

  void rewriteStmts(std::vector<HirStmt> &stmts, const std::string &fnOrigRetType) {
    for (auto &s : stmts) {
      if (s.kind == "var") {
        std::string origTy = s.type;
        if (s.expr) {
          std::string origInitTy = s.expr->type;
          rewriteExpr(s.expr, origTy);
          s.expr = coerceToUnionIfNeeded(std::move(s.expr), origInitTy, origTy, s.span);
          s.expr = cloneValueExprIfNeeded(std::move(s.expr), origTy, s.span);
        } else {
          std::string elem; uint32_t n = 0;
          if (parseFixedArrayType(stripNullish(origTy), elem, n)) {
            s.expr = makeFaZeroInitExpr(elem, n, s.span);
          }
        }
        if (!s.name.empty()) {
          narrowed.erase(s.name);
          if (!origTy.empty()) varOrigTypes[s.name] = origTy;
        }
        s.type = rewriteTypeStrForLower(s.type, info);
        continue;
      }
      if (s.kind == "return") {
        if (s.expr) {
          std::string origRetExprTy = s.expr->type;
          rewriteExpr(s.expr, fnOrigRetType);
          s.expr = coerceToUnionIfNeeded(std::move(s.expr), origRetExprTy, fnOrigRetType, s.span);
          s.expr = cloneValueExprIfNeeded(std::move(s.expr), fnOrigRetType, s.span);
        }
        continue;
      }
      if (s.kind == "if") {
        std::string recvName;
        const TaggedUnionLayoutMeta *u = nullptr;
        const TaggedUnionVariantMeta *vm = nullptr;
        bool isNeg = false;
        const bool isDisc = matchDiscriminantCond(s.cond.get(), recvName, u, vm, isNeg);
        const TaggedUnionVariantMeta *comp = isDisc ? complementVariant(u, vm) : nullptr;
        const bool thenMutates = isDisc && stmtsMutateVar(s.thenStmts, recvName);
        const bool thenExits = isDisc && stmtsAlwaysExit(s.thenStmts);
        const bool elseEmpty = s.elseStmts.empty();

        rewriteExpr(s.cond);

        {
          auto savedVar = varOrigTypes;
          auto savedNar = narrowed;
          if (isDisc) {
            if (!isNeg) narrowed[recvName] = {u, vm};
            else if (comp) narrowed[recvName] = {u, comp};
          }
          rewriteStmts(s.thenStmts, fnOrigRetType);
          varOrigTypes = std::move(savedVar);
          narrowed = std::move(savedNar);
        }
        if (!s.elseStmts.empty()) {
          auto savedVar = varOrigTypes;
          auto savedNar = narrowed;
          if (isDisc && !thenMutates) {
            if (isNeg) narrowed[recvName] = {u, vm};
            else if (comp) narrowed[recvName] = {u, comp};
          }
          rewriteStmts(s.elseStmts, fnOrigRetType);
          varOrigTypes = std::move(savedVar);
          narrowed = std::move(savedNar);
        }
        if (isDisc && !thenMutates && thenExits && elseEmpty) {
          if (isNeg) narrowed[recvName] = {u, vm};
          else if (comp) narrowed[recvName] = {u, comp};
        }
        continue;
      }
      if (s.kind == "switch" && s.expr && s.expr->kind == "prop_get" && s.expr->receiver) {
        std::string recvName = (s.expr->receiver->kind == "local") ? s.expr->receiver->name : "";
        std::string recvOrigTy = s.expr->receiver->type;
        if (!recvName.empty()) {
          auto oit = varOrigTypes.find(recvName);
          if (oit != varOrigTypes.end()) recvOrigTy = oit->second;
        }
        if (const auto *u = findUnionByTypeStr(recvOrigTy, info)) {
          if (s.expr->name == u->discriminantField) {
            const HirSpan sp = s.span;
            rewriteExpr(s.expr->receiver);
            s.expr = mkVtPropGet(std::move(s.expr->receiver), u->synthTypeId, "__tag", 0, u->tagType, sp);
            bool hasDefault = false;
            std::set<int32_t> covered;
            for (auto &c : s.cases) {
              const TaggedUnionVariantMeta *vm = nullptr;
              if (!c.test) hasDefault = true;
              else if (c.test->kind == "str_lit") {
                auto vit = u->variantByName.find(c.test->strVal);
                if (vit != u->variantByName.end()) {
                  vm = &u->variants[vit->second];
                  covered.insert(vm->tagValue);
                  c.test = mkVtInt(u->tagType, vm->tagValue, c.test->span);
                }
              } else if (c.test->kind == "int_lit") {
                int32_t tv = static_cast<int32_t>(parseInt64Val(c.test->intVal));
                auto vit = u->variantByTag.find(tv);
                if (vit != u->variantByTag.end()) {
                  vm = &u->variants[vit->second];
                  covered.insert(tv);
                  c.test = mkVtInt(u->tagType, tv, c.test->span);
                }
              }
              auto savedVar = varOrigTypes;
              auto savedNar = narrowed;
              if (vm && !recvName.empty()) narrowed[recvName] = {u, vm};
              rewriteStmts(c.body, fnOrigRetType);
              varOrigTypes = std::move(savedVar);
              narrowed = std::move(savedNar);
            }
            if (!hasDefault && covered.size() < u->variants.size()) {
              HirSwitchCase dc; dc.test = nullptr; dc.span = sp;
              HirStmt trap; trap.kind = "coro_trap"; trap.envSlot = 13; trap.span = sp;
              dc.body.push_back(std::move(trap));
              s.cases.push_back(std::move(dc));
            }
            continue;
          }
        }
      }
      if (s.kind == "block" || s.kind == "labeled" || s.kind == "scratch_scope") {
        rewriteScopedBlock(s.body, fnOrigRetType);
        continue;
      }
      if (s.kind == "for" || s.kind == "for_of" || s.kind == "ecs_for_query") {
        auto savedVar = varOrigTypes;
        auto savedNar = narrowed;
        rewriteExpr(s.expr);
        if (s.init) {
          std::vector<HirStmt> one;
          one.push_back(std::move(*s.init));
          rewriteStmts(one, fnOrigRetType);
          *s.init = std::move(one[0]);
        }
        rewriteExpr(s.cond);
        rewriteExpr(s.update);
        rewriteScopedBlock(s.body, fnOrigRetType);
        s.type = rewriteTypeStrForLower(s.type, info);
        for (auto &it : s.iterTypes) it = rewriteTypeStrForLower(it, info);
        varOrigTypes = std::move(savedVar);
        narrowed = std::move(savedNar);
        continue;
      }
      if (s.kind == "while" || s.kind == "do_while") {
        rewriteExpr(s.cond);
        rewriteScopedBlock(s.body, fnOrigRetType);
        continue;
      }
      if (s.kind == "try") {
        rewriteScopedBlock(s.body, fnOrigRetType);
        rewriteScopedBlock(s.catchBody, fnOrigRetType);
        rewriteScopedBlock(s.finallyBody, fnOrigRetType);
        continue;
      }
      rewriteExpr(s.expr);
      rewriteExpr(s.cond);
      rewriteExpr(s.update);
      if (s.init) {
        std::vector<HirStmt> one;
        one.push_back(std::move(*s.init));
        rewriteStmts(one, fnOrigRetType);
        *s.init = std::move(one[0]);
      }
      rewriteScopedBlock(s.thenStmts, fnOrigRetType);
      rewriteScopedBlock(s.elseStmts, fnOrigRetType);
      rewriteScopedBlock(s.body, fnOrigRetType);
      rewriteScopedBlock(s.catchBody, fnOrigRetType);
      rewriteScopedBlock(s.finallyBody, fnOrigRetType);
      for (auto &c : s.cases) {
        rewriteExpr(c.test);
        rewriteScopedBlock(c.body, fnOrigRetType);
      }
      s.type = rewriteTypeStrForLower(s.type, info);
      for (auto &it : s.iterTypes) it = rewriteTypeStrForLower(it, info);
    }
  }
};

} // namespace

bool lowerValueTypesInProgram(HirProgram &prog,
                              ValueTypesModuleInfo &info,
                              std::vector<HirDiagnostic> &diags) {
  if (info.empty()) return true;
  const size_t initialDiags = diags.size();

  int32_t maxTid = 500;
  for (const auto &td : prog.types) {
    if (td.numericTypeId > maxTid) maxTid = td.numericTypeId;
  }

  for (const auto &u : info.taggedUnions) {
    if (prog.findType(u.synthTypeId)) continue;
    HirTypeDecl ntd;
    ntd.id = u.synthTypeId;
    ntd.name = u.synthTypeName;
    ntd.kind = "value";
    ntd.numericTypeId = ++maxTid;
    ntd.fields.push_back({"__tag", u.tagType, 0, false, false, false, nullptr});
    for (size_t si = 1; si < u.slotTypes.size(); ++si) {
      ntd.fields.push_back({"__w" + std::to_string(si), u.slotTypes[si],
                            static_cast<int32_t>(si), false, false, false, nullptr});
    }
    prog.types.push_back(std::move(ntd));
  }
  prog.buildIndexes();

  ValueTypesRewriter rw{prog, info, diags, {}, {}, {}, {}, maxTid + 1};
  std::vector<std::string> origRetTypes;
  origRetTypes.reserve(prog.functions.size());
  for (const auto &fn : prog.functions) origRetTypes.push_back(fn.returnType);

  for (size_t fi = 0; fi < prog.functions.size(); ++fi) {
    auto &fn = prog.functions[fi];
    rw.varOrigTypes.clear();
    rw.narrowed.clear();
    for (const auto &p : fn.params) {
      if (!p.name.empty()) rw.varOrigTypes[p.name] = p.type;
    }
    rw.rewriteStmts(fn.body, origRetTypes[fi]);
  }

  // Synthesize pre-sized zero-initialized backing arrays for every FixedArray<T, N> field
  // inside class/@component/@value constructors (runs after any leading `super_ctor`).
  for (const auto &td : prog.types) {
    std::vector<const HirField *> faFields;
    for (const auto &f : td.fields) {
      if (f.isStatic) continue;
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(stripNullish(f.type), elem, n)) faFields.push_back(&f);
    }
    if (faFields.empty()) continue;
    for (auto &fn : prog.functions) {
      if (fn.kind != "constructor") continue;
      const bool matches = (!td.constructorId.empty() && fn.id == td.constructorId) ||
                           (!td.id.empty() && fn.ownerClass == td.id);
      if (!matches) continue;
      size_t insertPos = 0;
      if (!fn.body.empty() && fn.body[0].kind == "expr" && fn.body[0].expr &&
          fn.body[0].expr->kind == "super_ctor") {
        insertPos = 1;
      }
      std::vector<HirStmt> inits;
      inits.reserve(faFields.size());
      for (const HirField *f : faFields) {
        std::string elem; uint32_t n = 0;
        parseFixedArrayType(stripNullish(f->type), elem, n);
        std::string arrTy = "Array<" + rewriteTypeStrForLower(elem, info) + ">";
        auto selfRef = std::make_unique<HirExpr>();
        selfRef->kind = "this";
        selfRef->type = td.id;
        selfRef->span = fn.span;
        auto pset = std::make_unique<HirExpr>();
        pset->kind = "prop_set";
        pset->op = "=";
        pset->ownerType = td.id;
        pset->name = f->name;
        pset->fieldIndex = f->index;
        pset->type = arrTy;
        pset->receiver = std::move(selfRef);
        pset->right = rw.makeFaZeroInitExpr(elem, n, fn.span);
        pset->span = fn.span;
        HirStmt st;
        st.kind = "expr";
        st.expr = std::move(pset);
        st.span = fn.span;
        inits.push_back(std::move(st));
      }
      fn.body.insert(fn.body.begin() + static_cast<ptrdiff_t>(insertPos),
                     std::make_move_iterator(inits.begin()),
                     std::make_move_iterator(inits.end()));
    }
  }

  for (auto &td : prog.types) {
    for (auto &f : td.fields) f.type = rewriteTypeStrForLower(f.type, info);
    for (auto &f : td.staticFields) f.type = rewriteTypeStrForLower(f.type, info);
    for (auto &m : td.methods) {
      for (auto &pt : m.paramTypes) pt = rewriteTypeStrForLower(pt, info);
      m.returnType = rewriteTypeStrForLower(m.returnType, info);
    }
  }
  for (auto &g : prog.globals) {
    std::string origGt = g.type;
    std::string origInitTy = g.initExpr ? g.initExpr->type : "";
    rw.rewriteExpr(g.initExpr, origGt);
    g.initExpr = rw.coerceToUnionIfNeeded(std::move(g.initExpr), origInitTy, origGt, g.span);
    g.initExpr = rw.cloneValueExprIfNeeded(std::move(g.initExpr), origGt, g.span);
    g.type = rewriteTypeStrForLower(g.type, info);
  }
  for (auto &fn : prog.functions) {
    for (auto &p : fn.params) p.type = rewriteTypeStrForLower(p.type, info);
    fn.returnType = rewriteTypeStrForLower(fn.returnType, info);
  }

  for (auto &hf : rw.helpers) prog.functions.push_back(std::move(hf));
  prog.buildIndexes();
  return diags.size() == initialDiags;
}

} // namespace tsfg::unified
