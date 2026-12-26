// SPDX-License-Identifier: MIT
// Wave 2 Value-Plane Lowering (`FixedArray<T, N>` bounds-checked lowering and unboxed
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

std::unique_ptr<HirExpr> mkVtDefault(llvm::StringRef ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->span = sp; e->type = ty.str();
  if (ty == "bool" || ty == "boolean") { e->kind = "bool_lit"; e->boolVal = false; }
  else if (ty == "f16" || ty == "f32" || ty == "f64" || ty == "number") { e->kind = "float_lit"; e->floatVal = "0.0"; }
  else if (isIntScalarType(ty)) { e->kind = "int_lit"; e->intVal = "0"; }
  else if (ty == "string") { e->kind = "str_lit"; }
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

std::unique_ptr<HirExpr> packScalarToWord(std::unique_ptr<HirExpr> val, llvm::StringRef srcTy,
                                          llvm::StringRef wordTy, const HirSpan &sp) {
  if (srcTy == wordTy) return val;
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
  if (dstTy == wordTy) return word;
  if (dstTy == "f32" && wordTy == "u32") return mkVtConv("f32", "reinterpret", std::move(word), sp);
  if ((dstTy == "f64" || dstTy == "number") && wordTy == "u64") return mkVtConv(dstTy.str(), "reinterpret", std::move(word), sp);
  if (dstTy == "bool" || dstTy == "boolean") return mkVtBin("!==", "bool", std::move(word), mkVtInt(wordTy.str(), 0, sp), sp);
  return mkVtConv(dstTy.str(), "wrap", std::move(word), sp);
}

const TaggedUnionLayoutMeta *findUnionByTypeStr(llvm::StringRef rawType,
                                                const ValueTypesModuleInfo &info) {
  if (rawType.empty() || info.taggedUnions.empty()) return nullptr;
  auto it = info.unionByTypeKey.find(canonicalUnionKey(rawType));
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

std::string fixedArrayHelperKey(llvm::StringRef elemTy, uint32_t n, llvm::StringRef idxTy) {
  return sanitizeVtId(elemTy) + "_" + std::to_string(n) + "_" + sanitizeVtId(idxTy);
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

struct ValueTypesRewriter {
  HirProgram &prog;
  ValueTypesModuleInfo &info;
  std::vector<HirDiagnostic> &diags;
  std::vector<HirFunction> helpers;
  std::set<std::string> createdHelpers;
  std::map<std::string, std::string> varOrigTypes;
  std::map<std::string, std::pair<const TaggedUnionLayoutMeta *, const TaggedUnionVariantMeta *>> narrowed;

  std::string ensureFaGetHelper(const std::string &elemTy, uint32_t n, const std::string &rawIdxTy,
                                const HirSpan &sp) {
    std::string idxTy = normalizeIdxTyForFa(rawIdxTy);
    std::string fnId = "vt_fa_get:" + fixedArrayHelperKey(elemTy, n, idxTy);
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__fa_get_" + fixedArrayHelperKey(elemTy, n, idxTy);
    hf.kind = "function"; hf.returnType = elemTy; hf.span = sp;
    hf.params.push_back({"a", "Array<" + elemTy + ">", false, false, -1, nullptr});
    hf.params.push_back({"i", idxTy, false, false, -1, nullptr});
    hf.body.push_back(makeFaBoundsGuard(idxTy, n, sp));
    auto get = std::make_unique<HirExpr>();
    get->kind = "elem_get"; get->type = elemTy; get->span = sp;
    get->receiver = mkVtLocal("a", "Array<" + elemTy + ">", sp);
    get->args.push_back((idxTy == "i32" || idxTy == "u32")
                            ? mkVtLocal("i", idxTy, sp)
                            : mkVtConv("i32", "wrap", mkVtLocal("i", idxTy, sp), sp));
    hf.body.push_back(mkVtReturn(std::move(get), sp));
    helpers.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureFaSetHelper(const std::string &elemTy, uint32_t n, const std::string &rawIdxTy,
                                const HirSpan &sp) {
    std::string idxTy = normalizeIdxTyForFa(rawIdxTy);
    std::string fnId = "vt_fa_set:" + fixedArrayHelperKey(elemTy, n, idxTy);
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__fa_set_" + fixedArrayHelperKey(elemTy, n, idxTy);
    hf.kind = "function"; hf.returnType = elemTy; hf.span = sp;
    hf.params.push_back({"a", "Array<" + elemTy + ">", false, false, -1, nullptr});
    hf.params.push_back({"i", idxTy, false, false, -1, nullptr});
    hf.params.push_back({"v", elemTy, false, false, -1, nullptr});
    hf.body.push_back(makeFaBoundsGuard(idxTy, n, sp));
    auto set = std::make_unique<HirExpr>();
    set->kind = "elem_set"; set->op = "="; set->type = elemTy; set->span = sp;
    set->receiver = mkVtLocal("a", "Array<" + elemTy + ">", sp);
    set->args.push_back((idxTy == "i32" || idxTy == "u32")
                            ? mkVtLocal("i", idxTy, sp)
                            : mkVtConv("i32", "wrap", mkVtLocal("i", idxTy, sp), sp));
    set->args.push_back(mkVtLocal("v", elemTy, sp));
    HirStmt es; es.kind = "expr"; es.expr = std::move(set); es.span = sp;
    hf.body.push_back(std::move(es));
    hf.body.push_back(mkVtReturn(mkVtLocal("v", elemTy, sp), sp));
    helpers.push_back(std::move(hf));
    return fnId;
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
      const auto &[fname, slotIdx] = vm.fieldToSlot[fi];
      const std::string &fty = vm.fieldTypes[fi];
      int32_t srcIdx = 0;
      if (vtd) {
        for (const auto &df : vtd->fields) {
          if (df.name == fname) { srcIdx = df.index; break; }
        }
      }
      auto rd = mkVtPropGet(mkVtLocal("v", vm.variantTypeId, sp), vm.variantTypeId, fname, srcIdx, fty, sp);
      slotInits[slotIdx] = packScalarToWord(std::move(rd), fty, u.slotTypes[slotIdx], sp);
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

  std::string ensureTuGetHelper(const TaggedUnionLayoutMeta &u, const TaggedUnionVariantMeta &vm,
                                const std::string &fieldName, const std::string &fieldType,
                                int32_t slotIdx, const HirSpan &sp) {
    std::string fnId = "vt_tu_get:" + u.synthTypeName + ":" + sanitizeVtId(vm.variantTypeName) + ":" + fieldName;
    if (!createdHelpers.insert(fnId).second) return fnId;

    HirFunction hf;
    hf.id = fnId; hf.name = "__tu_get_" + u.synthTypeName + "_" + sanitizeVtId(vm.variantTypeName) + "_" + fieldName;
    hf.kind = "function"; hf.returnType = fieldType; hf.span = sp;
    hf.params.push_back({"u", u.synthTypeId, false, false, -1, nullptr});

    HirStmt g; g.kind = "if"; g.span = sp;
    g.cond = mkVtBin("!==", "bool",
                     mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId, "__tag", 0, u.tagType, sp),
                     mkVtInt(u.tagType, vm.tagValue, sp), sp);
    HirStmt trap; trap.kind = "coro_trap"; trap.envSlot = 13; trap.span = sp;
    g.thenStmts.push_back(std::move(trap));
    hf.body.push_back(std::move(g));

    auto rawWord = mkVtPropGet(mkVtLocal("u", u.synthTypeId, sp), u.synthTypeId,
                               "__w" + std::to_string(slotIdx), slotIdx, u.slotTypes[slotIdx], sp);
    hf.body.push_back(mkVtReturn(unpackWordToScalar(std::move(rawWord), u.slotTypes[slotIdx], fieldType, sp), sp));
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
      for (size_t fi = 0; fi < vm.fieldToSlot.size(); ++fi) {
        int32_t slotIdx = vm.fieldToSlot[fi].second;
        const std::string &fty = vm.fieldTypes[fi];
        auto wa = mkVtPropGet(mkVtLocal("a", u.synthTypeId, sp), u.synthTypeId,
                              "__w" + std::to_string(slotIdx), slotIdx, u.slotTypes[slotIdx], sp);
        auto wb = mkVtPropGet(mkVtLocal("b", u.synthTypeId, sp), u.synthTypeId,
                              "__w" + std::to_string(slotIdx), slotIdx, u.slotTypes[slotIdx], sp);
        std::unique_ptr<HirExpr> eqExpr = (fty == "f32" || fty == "f64" || fty == "number")
            ? mkVtBin("===", "bool", unpackWordToScalar(std::move(wa), u.slotTypes[slotIdx], fty, sp),
                      unpackWordToScalar(std::move(wb), u.slotTypes[slotIdx], fty, sp), sp)
            : mkVtBin("===", "bool", std::move(wa), std::move(wb), sp);
        acc = acc ? mkVtBin("&&", "bool", std::move(acc), std::move(eqExpr), sp) : std::move(eqExpr);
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
            int32_t si = vm.fieldToSlot[fi].second;
            slotInits[si] = packScalarToWord(std::move(p.value), vm.fieldTypes[fi], u->slotTypes[si], sp);
            break;
          }
        }
      }
      for (size_t si = 1; si < u->slotTypes.size(); ++si) {
        auto it = slotInits.find(static_cast<int32_t>(si));
        tu->props.push_back({"__w" + std::to_string(si),
                             it != slotInits.end() ? std::move(it->second) : mkVtInt(u->slotTypes[si], 0, sp),
                             false});
      }
      return tu;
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
    emptyArr->kind = "array_lit";
    emptyArr->type = arrTy;
    emptyArr->span = sp;
    HirStmt va;
    va.kind = "var";
    va.name = "a";
    va.type = arrTy;
    va.mutableVar = true;
    va.expr = std::move(emptyArr);
    va.span = sp;
    hf.body.push_back(std::move(va));

    HirStmt vi;
    vi.kind = "var";
    vi.name = "i";
    vi.type = "i32";
    vi.mutableVar = true;
    vi.expr = mkVtInt("i32", 0, sp);
    vi.span = sp;
    hf.body.push_back(std::move(vi));

    HirStmt loop;
    loop.kind = "while";
    loop.span = sp;
    loop.cond = mkVtBin("<", "bool", mkVtLocal("i", "i32", sp), mkVtInt("i32", n, sp), sp);
    auto push = std::make_unique<HirExpr>();
    push->kind = "arr_op";
    push->op = "push";
    push->type = "u32";
    push->receiver = mkVtLocal("a", arrTy, sp);
    push->args.push_back(makeVtZeroValueExpr(origElemTy, sp));
    push->span = sp;
    HirStmt ps;
    ps.kind = "expr";
    ps.expr = std::move(push);
    ps.span = sp;
    loop.body.push_back(std::move(ps));
    auto inc = std::make_unique<HirExpr>();
    inc->kind = "assign";
    inc->op = "=";
    inc->type = "i32";
    inc->left = mkVtLocal("i", "i32", sp);
    inc->right = mkVtBin("+", "i32", mkVtLocal("i", "i32", sp), mkVtInt("i32", 1, sp), sp);
    inc->span = sp;
    HirStmt is;
    is.kind = "expr";
    is.expr = std::move(inc);
    is.span = sp;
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
      lit->kind = "array_lit";
      lit->type = arrTy;
      lit->span = sp;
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
    if (const HirTypeDecl *td = prog.findType(s)) {
      if (td->kind == "value" || td->kind == "component") {
        auto obj = std::make_unique<HirExpr>();
        obj->kind = "object_lit";
        obj->type = td->id;
        obj->span = sp;
        for (const auto &f : td->fields) {
          if (!f.isStatic) obj->props.push_back({f.name, makeVtZeroValueExpr(f.type, sp), false});
        }
        return obj;
      }
    }
    return mkVtDefault(s, sp);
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
        std::string idxTy = e->args[0] ? e->args[0]->type : "i32";
        rewriteExpr(e->receiver);
        rewriteExpr(e->args[0]);
        std::string fnId = ensureFaGetHelper(elem, n, idxTy, sp);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(std::move(e->args[0]));
        e = mkVtCall(fnId, "__fa_get", elem, std::move(args), sp);
        return;
      }
    }

    if (e->kind == "elem_set" && e->receiver && e->args.size() >= 2) {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(stripNullish(e->receiver->type), elem, n)) {
        std::string idxTy = e->args[0] ? e->args[0]->type : "i32";
        rewriteExpr(e->receiver);
        rewriteExpr(e->args[0]);
        rewriteExpr(e->args[1]);
        std::string fnId = ensureFaSetHelper(elem, n, idxTy, sp);
        std::vector<std::unique_ptr<HirExpr>> args;
        args.push_back(std::move(e->receiver));
        args.push_back(std::move(e->args[0]));
        if (!e->op.empty() && e->op != "=") {
          std::string getFn = ensureFaGetHelper(elem, n, idxTy, sp);
          std::vector<std::unique_ptr<HirExpr>> ga;
          ga.push_back(cloneVtExpr(args[0].get()));
          ga.push_back(cloneVtExpr(args[1].get()));
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          args.push_back(mkVtBin(binOp, elem, mkVtCall(getFn, "__fa_get", elem, std::move(ga), sp),
                                 std::move(e->args[1]), sp));
        } else {
          args.push_back(std::move(e->args[1]));
        }
        e = mkVtCall(fnId, "__fa_set", elem, std::move(args), sp);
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
      if (e->left->kind == "prop_get" && e->left->receiver) {
        if (const auto *u = findUnionByTypeStr(e->left->receiver->type, info)) {
          if (e->left->name == u->discriminantField) {
            int32_t tagVal = 0; bool matched = false;
            if (e->right->kind == "str_lit") {
              auto it = u->variantByName.find(e->right->strVal);
              if (it != u->variantByName.end()) { tagVal = u->variants[it->second].tagValue; matched = true; }
            } else if (e->right->kind == "int_lit") {
              tagVal = static_cast<int32_t>(parseInt64Val(e->right->intVal)); matched = true;
            }
            if (matched) {
              rewriteExpr(e->left->receiver);
              e->left = mkVtPropGet(std::move(e->left->receiver), u->synthTypeId, "__tag", 0, u->tagType, sp);
              e->right = mkVtInt(u->tagType, tagVal, sp);
              return;
            }
          }
        }
      }
    }

    if (e->kind == "prop_get" && e->receiver && e->receiver->kind == "local") {
      auto nit = narrowed.find(e->receiver->name);
      if (nit != narrowed.end()) {
        const auto *u = nit->second.first;
        const auto *vm = nit->second.second;
        if (e->name == u->discriminantField && !u->isStringDiscriminant) {
          e = mkVtConv("i32", "wrap", mkVtPropGet(mkVtLocal(e->receiver->name, u->synthTypeId, sp),
                                                  u->synthTypeId, "__tag", 0, u->tagType, sp), sp);
          return;
        }
        for (size_t fi = 0; fi < vm->fieldToSlot.size(); ++fi) {
          if (vm->fieldToSlot[fi].first == e->name) {
            std::string fnId = ensureTuGetHelper(*u, *vm, e->name, vm->fieldTypes[fi], vm->fieldToSlot[fi].second, sp);
            std::vector<std::unique_ptr<HirExpr>> args;
            args.push_back(mkVtLocal(e->receiver->name, u->synthTypeId, sp));
            e = mkVtCall(fnId, "__tu_get", vm->fieldTypes[fi], std::move(args), sp);
            return;
          }
        }
      }
      auto oit = varOrigTypes.find(e->receiver->name);
      if (oit != varOrigTypes.end()) {
        if (const auto *u = findUnionByTypeStr(oit->second, info)) {
          if (e->name == u->discriminantField && !u->isStringDiscriminant) {
            e = mkVtConv("i32", "wrap", mkVtPropGet(mkVtLocal(e->receiver->name, u->synthTypeId, sp),
                                                    u->synthTypeId, "__tag", 0, u->tagType, sp), sp);
            return;
          }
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
        for (auto &a : e->args) rewriteExpr(a, elem);
        while (e->args.size() < n) e->args.push_back(mkVtDefault(elem, sp));
        e->type = "Array<" + rewriteTypeStrForLower(elem, info) + ">";
        return;
      }
    }

    if (e->kind == "call" && !e->target.empty()) {
      if (const HirFunction *callee = prog.findFunction(e->target)) {
        for (size_t i = 0; i < e->args.size() && i < callee->params.size(); ++i) {
          std::string pt = callee->params[i].type;
          std::string origArgTy = e->args[i] ? e->args[i]->type : "";
          rewriteExpr(e->args[i], pt);
          e->args[i] = coerceToUnionIfNeeded(std::move(e->args[i]), origArgTy, pt,
                                               e->args[i] ? e->args[i]->span : sp);
        }
        e->type = rewriteTypeStrForLower(e->type, info);
        return;
      }
    }

    if (e->kind == "object_lit") {
      std::string origObjTy = stripNullish(e->type);
      for (auto &p : e->props) rewriteExpr(p.value);
      if (const HirTypeDecl *td = prog.findType(origObjTy)) {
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

    if (e->kind == "assign" && e->left && e->right) {
      std::string lt = e->left->type;
      std::string origRt = e->right->type;
      rewriteExpr(e->left);
      rewriteExpr(e->right, lt);
      e->right = coerceToUnionIfNeeded(std::move(e->right), origRt, lt, sp);
    } else {
      rewriteExpr(e->left);
      rewriteExpr(e->right);
    }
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
    for (auto &a : e->args) rewriteExpr(a);
    for (auto &p : e->props) rewriteExpr(p.value);
    if (e->kind == "local") {
      auto nit = narrowed.find(e->name);
      e->type = (nit != narrowed.end()) ? nit->second.first->synthTypeId : rewriteTypeStrForLower(e->type, info);
    } else {
      e->type = rewriteTypeStrForLower(e->type, info);
    }
    e->ownerType = rewriteTypeStrForLower(e->ownerType, info);
  }

  void rewriteStmts(std::vector<HirStmt> &stmts, const std::string &fnOrigRetType) {
    for (auto &s : stmts) {
      if (s.kind == "var") {
        std::string origTy = s.type;
        if (!s.name.empty() && !origTy.empty()) varOrigTypes[s.name] = origTy;
        if (s.expr) {
          std::string origInitTy = s.expr->type;
          rewriteExpr(s.expr, origTy);
          s.expr = coerceToUnionIfNeeded(std::move(s.expr), origInitTy, origTy, s.span);
        } else {
          std::string elem; uint32_t n = 0;
          if (parseFixedArrayType(stripNullish(origTy), elem, n)) {
            s.expr = makeFaZeroInitExpr(elem, n, s.span);
          }
        }
        s.type = rewriteTypeStrForLower(s.type, info);
        continue;
      }
      if (s.kind == "return") {
        if (s.expr) {
          std::string origRetExprTy = s.expr->type;
          rewriteExpr(s.expr, fnOrigRetType);
          s.expr = coerceToUnionIfNeeded(std::move(s.expr), origRetExprTy, fnOrigRetType, s.span);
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
              auto saved = narrowed;
              if (vm && !recvName.empty()) narrowed[recvName] = {u, vm};
              rewriteStmts(c.body, fnOrigRetType);
              narrowed = std::move(saved);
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
      rewriteExpr(s.expr);
      rewriteExpr(s.cond);
      rewriteExpr(s.update);
      if (s.init) {
        std::vector<HirStmt> one;
        one.push_back(std::move(*s.init));
        rewriteStmts(one, fnOrigRetType);
        *s.init = std::move(one[0]);
      }
      rewriteStmts(s.thenStmts, fnOrigRetType);
      rewriteStmts(s.elseStmts, fnOrigRetType);
      rewriteStmts(s.body, fnOrigRetType);
      rewriteStmts(s.catchBody, fnOrigRetType);
      rewriteStmts(s.finallyBody, fnOrigRetType);
      for (auto &c : s.cases) {
        rewriteExpr(c.test);
        rewriteStmts(c.body, fnOrigRetType);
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

  ValueTypesRewriter rw{prog, info, diags, {}, {}, {}, {}};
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
