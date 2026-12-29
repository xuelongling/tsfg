// SPDX-License-Identifier: MIT
// Wave 2 Value-Plane Layout Verification & Metadata (`FixedArray<T, N>` & `@value` tagged unions).
#include "value-types-lower.h"
#include <algorithm>
#include <set>

namespace tsfg::unified {

namespace {

uint32_t alignUpU32(uint32_t v, uint32_t a) {
  if (a <= 1u) return v;
  uint32_t rem = v % a;
  return rem == 0u ? v : (v + (a - rem));
}

uint32_t nextPow2AtLeast(uint32_t v, uint32_t minVal) {
  uint32_t p = minVal > 0 ? minVal : 1u;
  while (p < v && p < 64u) p <<= 1u;
  return p;
}

void addVtDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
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

std::string joinParts(const std::vector<std::string> &parts) {
  std::string out;
  for (size_t i = 0; i < parts.size(); ++i) {
    if (i > 0) out.push_back('|');
    out += parts[i];
  }
  return out;
}

std::string slotWordTypeForScalar(llvm::StringRef ty) {
  if (ty == "i64" || ty == "u64" || ty == "f64" || ty == "number" ||
      ty == "isize" || ty == "usize" || ty == "fx64" || isHandleType(ty)) {
    return "u64";
  }
  return "u32";
}

bool collectVariantLeafDescs(llvm::StringRef rawType, const HirProgram &prog,
                             const std::string &pathPrefix,
                             std::vector<std::pair<std::string, std::string>> &outLeaves,
                             std::set<std::string> &visiting) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (t.empty() || t == "void" || t == "undefined" || t == "null") return false;
  if (t == "fx32") { outLeaves.push_back({pathPrefix, "i32"}); return true; }
  if (t == "fx64") { outLeaves.push_back({pathPrefix, "i64"}); return true; }
  if (isScalarType(t)) { outLeaves.push_back({pathPrefix, t.str()}); return true; }
  if (isHandleType(t)) { outLeaves.push_back({pathPrefix, "u64"}); return true; }
  if (t == "Vec2f") {
    outLeaves.push_back({pathPrefix + ".x", "f32"});
    outLeaves.push_back({pathPrefix + ".y", "f32"});
    return true;
  }
  if (t == "Vec3f") {
    outLeaves.push_back({pathPrefix + ".x", "f32"});
    outLeaves.push_back({pathPrefix + ".y", "f32"});
    outLeaves.push_back({pathPrefix + ".z", "f32"});
    return true;
  }
  if (t == "Vec4f" || t == "Quatf") {
    outLeaves.push_back({pathPrefix + ".x", "f32"});
    outLeaves.push_back({pathPrefix + ".y", "f32"});
    outLeaves.push_back({pathPrefix + ".z", "f32"});
    outLeaves.push_back({pathPrefix + ".w", "f32"});
    return true;
  }
  if (t == "Mat4f") {
    static const char *kCols[4] = {".c0", ".c1", ".c2", ".c3"};
    static const char *kComps[4] = {".x", ".y", ".z", ".w"};
    for (int c = 0; c < 4; ++c) {
      for (int k = 0; k < 4; ++k) {
        outLeaves.push_back({pathPrefix + kCols[c] + kComps[k], "f32"});
      }
    }
    return true;
  }
  if (t == "Vec2fx") {
    outLeaves.push_back({pathPrefix + ".x", "i32"});
    outLeaves.push_back({pathPrefix + ".y", "i32"});
    return true;
  }
  if (t == "Vec3fx") {
    outLeaves.push_back({pathPrefix + ".x", "i32"});
    outLeaves.push_back({pathPrefix + ".y", "i32"});
    outLeaves.push_back({pathPrefix + ".z", "i32"});
    return true;
  }
  if (t == "string" || t == "any" || t == "unknown" || isArrayType(t) ||
      isMapType(t) || isSetType(t) || isFunctionType(t)) {
    return false;
  }
  const HirTypeDecl *td = prog.findType(t);
  if (!td || (td->kind != "value" && td->kind != "component")) return false;
  if (!visiting.insert(td->id).second) return false;
  for (const auto &f : td->fields) {
    if (f.isStatic) continue;
    if (!collectVariantLeafDescs(f.type, prog, pathPrefix + "." + f.name, outLeaves, visiting)) {
      visiting.erase(td->id);
      return false;
    }
  }
  visiting.erase(td->id);
  return true;
}

bool computeValueTypeMetricsRec(llvm::StringRef rawType, const HirProgram &prog,
                                std::set<std::string> &visiting,
                                uint32_t &byteSizeOut, uint32_t &alignOut,
                                uint32_t &leafCountOut) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (t.empty() || t == "void" || t == "undefined" || t == "null") return false;
  if (t == "bool" || t == "boolean" || t == "i8" || t == "u8") {
    byteSizeOut = 1; alignOut = 1; leafCountOut = 1; return true;
  }
  if (t == "i16" || t == "u16" || t == "f16") {
    byteSizeOut = 2; alignOut = 2; leafCountOut = 1; return true;
  }
  if (t == "i32" || t == "u32" || t == "f32" || t == "fx32") {
    byteSizeOut = 4; alignOut = 4; leafCountOut = 1; return true;
  }
  if (t == "i64" || t == "u64" || t == "f64" || t == "number" ||
      t == "isize" || t == "usize" || t == "fx64") {
    byteSizeOut = 8; alignOut = 8; leafCountOut = 1; return true;
  }
  if (t == "Vec2f" || t == "Vec2fx") { byteSizeOut = 8; alignOut = 4; leafCountOut = 2; return true; }
  if (t == "Vec3f" || t == "Vec3fx") { byteSizeOut = 12; alignOut = 4; leafCountOut = 3; return true; }
  if (t == "Vec4f" || t == "Quatf") { byteSizeOut = 16; alignOut = 4; leafCountOut = 4; return true; }
  if (t == "Mat4f") { byteSizeOut = 64; alignOut = 4; leafCountOut = 16; return true; }
  if (isHandleType(t)) { byteSizeOut = 8; alignOut = 4; leafCountOut = 2; return true; }

  std::string elem;
  int64_t len = 0;
  bool validInt = false;
  if (parseFixedArrayRaw(t, elem, len, validInt)) {
    if (!validInt || len < static_cast<int64_t>(kFixedArrayMinLen) ||
        len > static_cast<int64_t>(kFixedArrayMaxLen)) {
      return false;
    }
    uint32_t eSz = 0, eAl = 1, eLeaves = 0;
    if (!computeValueTypeMetricsRec(elem, prog, visiting, eSz, eAl, eLeaves)) return false;
    byteSizeOut = alignUpU32(eSz, eAl) * static_cast<uint32_t>(len);
    alignOut = eAl;
    leafCountOut = eLeaves * static_cast<uint32_t>(len);
    return true;
  }

  if (t == "string" || t == "any" || t == "unknown" || isArrayType(t) ||
      isMapType(t) || isSetType(t) || isFunctionType(t)) {
    return false;
  }

  const HirTypeDecl *td = prog.findType(t);
  if (!td || (td->kind != "value" && td->kind != "component")) return false;
  if (!visiting.insert(td->id).second) return false;

  uint32_t cur = 0, maxAl = 1, leaves = 0;
  for (const auto &f : td->fields) {
    if (f.isStatic) continue;
    uint32_t fSz = 0, fAl = 1, fLeaves = 0;
    if (!computeValueTypeMetricsRec(f.type, prog, visiting, fSz, fAl, fLeaves)) {
      visiting.erase(td->id);
      return false;
    }
    cur = alignUpU32(cur, fAl) + fSz;
    if (fAl > maxAl) maxAl = fAl;
    leaves += fLeaves;
  }
  visiting.erase(td->id);
  byteSizeOut = alignUpU32(cur, maxAl);
  alignOut = maxAl;
  leafCountOut = leaves;
  return true;
}

void scanTypeStrForFixedArrays(llvm::StringRef raw, const HirSpan &sp,
                               const HirProgram &prog,
                               ValueTypesModuleInfo &info,
                               std::set<std::string> &seenBad,
                               std::vector<HirDiagnostic> &diags) {
  std::string s = stripNullish(raw);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (!t.starts_with("FixedArray<") || !t.ends_with(">")) return;

  std::string elem;
  int64_t len = 0;
  bool validInt = false;
  if (!parseFixedArrayRaw(t, elem, len, validInt)) return;

  if (!validInt || len < static_cast<int64_t>(kFixedArrayMinLen) ||
      len > static_cast<int64_t>(kFixedArrayMaxLen)) {
    if (seenBad.insert(t.str()).second) {
      addVtDiag(diags, "r01-d-integer-range", "r01-types", "types",
                "FixedArray length N must be an integer in 1..65536 (got '" + t.str() + "')",
                sp);
    }
    return;
  }

  scanTypeStrForFixedArrays(elem, sp, prog, info, seenBad, diags);
  if (info.fixedArrays.count(t.str())) return;

  uint32_t eSz = 0, eAl = 1, eLeaves = 0;
  if (!computeValueTypeMetrics(elem, prog, eSz, eAl, eLeaves)) {
    if (seenBad.insert(t.str()).second) {
      addVtDiag(diags, "r01-value-nonvalue", "r01-values", "types",
                "FixedArray element type '" + elem + "' must be a pure value type with zero managed refs",
                sp);
    }
    return;
  }
  uint32_t stride = alignUpU32(eSz, eAl);
  FixedArrayLayoutMeta m;
  m.typeStr = t.str();
  m.elementType = elem;
  m.count = static_cast<uint32_t>(len);
  m.leafCount = eLeaves * m.count;
  m.elemByteSize = eSz;
  m.elemAlign = eAl;
  m.byteSize = stride * m.count;
  m.isFixedBlob = (m.leafCount > kFixedArraySoaMaxLeaves);
  m.alignBytes = m.isFixedBlob ? nextPow2AtLeast(std::max<uint32_t>(eAl, 16u), 16u)
                               : nextPow2AtLeast(eAl, 1u);
  m.soaRowStride = alignUpU32(m.byteSize, std::min<uint32_t>(m.alignBytes, 64u));
  info.fixedArrays[t.str()] = std::move(m);
}

void scanExprFixedArrays(const HirExpr *e, const HirProgram &prog,
                         ValueTypesModuleInfo &info, std::set<std::string> &seenBad,
                         std::vector<HirDiagnostic> &diags) {
  if (!e) return;
  scanTypeStrForFixedArrays(e->type, e->span, prog, info, seenBad, diags);
  scanTypeStrForFixedArrays(e->ownerType, e->span, prog, info, seenBad, diags);
  for (const auto &ta : e->typeArgs) scanTypeStrForFixedArrays(ta, e->span, prog, info, seenBad, diags);
  scanExprFixedArrays(e->left.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(e->right.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(e->cond.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(e->thenExpr.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(e->elseExpr.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(e->receiver.get(), prog, info, seenBad, diags);
  for (const auto &a : e->args) scanExprFixedArrays(a.get(), prog, info, seenBad, diags);
  for (const auto &p : e->props) scanExprFixedArrays(p.value.get(), prog, info, seenBad, diags);
}

void scanStmtsFixedArrays(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                          ValueTypesModuleInfo &info, std::set<std::string> &seenBad,
                          std::vector<HirDiagnostic> &diags);

void scanStmtFixedArrays(const HirStmt &s, const HirProgram &prog,
                         ValueTypesModuleInfo &info, std::set<std::string> &seenBad,
                         std::vector<HirDiagnostic> &diags) {
  scanTypeStrForFixedArrays(s.type, s.span, prog, info, seenBad, diags);
  for (const auto &it : s.iterTypes) scanTypeStrForFixedArrays(it, s.span, prog, info, seenBad, diags);
  scanExprFixedArrays(s.expr.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(s.cond.get(), prog, info, seenBad, diags);
  scanExprFixedArrays(s.update.get(), prog, info, seenBad, diags);
  if (s.init) scanStmtFixedArrays(*s.init, prog, info, seenBad, diags);
  scanStmtsFixedArrays(s.thenStmts, prog, info, seenBad, diags);
  scanStmtsFixedArrays(s.elseStmts, prog, info, seenBad, diags);
  scanStmtsFixedArrays(s.body, prog, info, seenBad, diags);
  scanStmtsFixedArrays(s.catchBody, prog, info, seenBad, diags);
  scanStmtsFixedArrays(s.finallyBody, prog, info, seenBad, diags);
  for (const auto &c : s.cases) {
    scanExprFixedArrays(c.test.get(), prog, info, seenBad, diags);
    scanStmtsFixedArrays(c.body, prog, info, seenBad, diags);
  }
}

void scanStmtsFixedArrays(const std::vector<HirStmt> &stmts, const HirProgram &prog,
                          ValueTypesModuleInfo &info, std::set<std::string> &seenBad,
                          std::vector<HirDiagnostic> &diags) {
  for (const auto &s : stmts) scanStmtFixedArrays(s, prog, info, seenBad, diags);
}

bool hasFixedArrayInExpr(const HirExpr *e) {
  if (!e) return false;
  if (e->type.find("FixedArray<") != std::string::npos) return true;
  if (e->ownerType.find("FixedArray<") != std::string::npos) return true;
  for (const auto &ta : e->typeArgs) if (ta.find("FixedArray<") != std::string::npos) return true;
  if (hasFixedArrayInExpr(e->left.get()) || hasFixedArrayInExpr(e->right.get()) ||
      hasFixedArrayInExpr(e->cond.get()) || hasFixedArrayInExpr(e->thenExpr.get()) ||
      hasFixedArrayInExpr(e->elseExpr.get()) || hasFixedArrayInExpr(e->receiver.get())) {
    return true;
  }
  for (const auto &a : e->args) if (hasFixedArrayInExpr(a.get())) return true;
  for (const auto &p : e->props) if (hasFixedArrayInExpr(p.value.get())) return true;
  return false;
}

bool hasFixedArrayInStmts(const std::vector<HirStmt> &stmts);

bool hasFixedArrayInStmt(const HirStmt &s) {
  if (s.type.find("FixedArray<") != std::string::npos) return true;
  if (hasFixedArrayInExpr(s.expr.get()) || hasFixedArrayInExpr(s.cond.get()) ||
      hasFixedArrayInExpr(s.update.get())) {
    return true;
  }
  if (s.init && hasFixedArrayInStmt(*s.init)) return true;
  if (hasFixedArrayInStmts(s.thenStmts) || hasFixedArrayInStmts(s.elseStmts) ||
      hasFixedArrayInStmts(s.body) || hasFixedArrayInStmts(s.catchBody) ||
      hasFixedArrayInStmts(s.finallyBody)) {
    return true;
  }
  for (const auto &c : s.cases) {
    if (hasFixedArrayInExpr(c.test.get()) || hasFixedArrayInStmts(c.body)) return true;
  }
  return false;
}

bool hasFixedArrayInStmts(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (hasFixedArrayInStmt(s)) return true;
  return false;
}

} // namespace

bool parseFixedArrayRaw(llvm::StringRef raw, std::string &elemOut, int64_t &lenOut, bool &validInt) {
  llvm::StringRef t = raw.trim();
  if (!t.starts_with("FixedArray<") || !t.ends_with(">")) return false;
  llvm::StringRef inner = t.slice(11, t.size() - 1);
  int depth = 0;
  size_t comma = llvm::StringRef::npos;
  for (size_t i = 0; i < inner.size(); ++i) {
    char c = inner[i];
    if (c == '<' || c == '(' || c == '[') depth++;
    else if (c == '>' || c == ')' || c == ']') depth--;
    else if (c == ',' && depth == 0) { comma = i; break; }
  }
  if (comma == llvm::StringRef::npos) return false;
  elemOut = inner.slice(0, comma).trim().str();
  llvm::StringRef lenStr = inner.slice(comma + 1, inner.size()).trim();
  validInt = !lenStr.empty() && !lenStr.getAsInteger(10, lenOut);
  return true;
}

bool computeValueTypeMetrics(llvm::StringRef rawType, const HirProgram &prog,
                             uint32_t &byteSizeOut, uint32_t &alignOut, uint32_t &leafCountOut) {
  std::set<std::string> visiting;
  return computeValueTypeMetricsRec(rawType, prog, visiting, byteSizeOut, alignOut, leafCountOut);
}

bool programHasValueTypesP0B(const HirProgram &prog) {
  for (const auto &td : prog.types) {
    if (td.kind == "tagged_union") return true;
    for (const auto &f : td.fields) {
      if (f.type.find("FixedArray<") != std::string::npos) return true;
    }
  }
  for (const auto &g : prog.globals) {
    if (g.type.find("FixedArray<") != std::string::npos || hasFixedArrayInExpr(g.initExpr.get())) {
      return true;
    }
  }
  for (const auto &fn : prog.functions) {
    if (fn.returnType.find("FixedArray<") != std::string::npos) return true;
    for (const auto &p : fn.params) {
      if (p.type.find("FixedArray<") != std::string::npos) return true;
    }
    if (hasFixedArrayInStmts(fn.body)) return true;
  }
  return false;
}

bool collectAndVerifyValueTypes(const HirProgram &prog,
                                ValueTypesModuleInfo &outInfo,
                                std::vector<HirDiagnostic> &diags) {
  outInfo = ValueTypesModuleInfo{};
  const size_t initialDiags = diags.size();
  std::set<std::string> seenBad;

  for (const auto &td : prog.types) {
    for (const auto &f : td.fields) {
      scanTypeStrForFixedArrays(f.type, f.span, prog, outInfo, seenBad, diags);
      auto fit = outInfo.fixedArrays.find(stripNullish(f.type));
      if (fit != outInfo.fixedArrays.end()) {
        std::string key = (!td.id.empty() ? td.id : td.name) + "." + f.name;
        outInfo.fieldFixedArrays[key] = fit->second;
      }
    }
  }
  for (const auto &g : prog.globals) {
    scanTypeStrForFixedArrays(g.type, g.span, prog, outInfo, seenBad, diags);
    scanExprFixedArrays(g.initExpr.get(), prog, outInfo, seenBad, diags);
  }
  for (const auto &fn : prog.functions) {
    scanTypeStrForFixedArrays(fn.returnType, fn.span, prog, outInfo, seenBad, diags);
    for (const auto &p : fn.params) scanTypeStrForFixedArrays(p.type, p.span, prog, outInfo, seenBad, diags);
    scanStmtsFixedArrays(fn.body, prog, outInfo, seenBad, diags);
  }

  for (const auto &td : prog.types) {
    if (td.kind != "tagged_union") continue;
    if (td.variants.empty()) {
      addVtDiag(diags, "r01-value-nonvalue", "r01-values", "types",
                "tagged_union '" + td.name + "' has no variants", td.span);
      continue;
    }

    TaggedUnionLayoutMeta u;
    u.unionId = td.id;
    u.unionName = td.name;
    u.synthTypeName = "__TU_" + sanitizeVtId(td.name);
    u.synthTypeId = "tu:" + u.synthTypeName;
    u.discriminantField = td.discriminantField;
    u.discriminantBits = (td.discriminantBits == 16 || td.variants.size() > 256) ? 16 : 8;
    u.tagType = (u.discriminantBits == 16) ? "u16" : "u8";
    u.slotTypes.push_back(u.tagType);

    std::vector<HirUnionVariant> sortedVars = td.variants;
    std::sort(sortedVars.begin(), sortedVars.end(), [](const HirUnionVariant &a, const HirUnionVariant &b) {
      if (a.tagValue != b.tagValue) return a.tagValue < b.tagValue;
      return a.type < b.type;
    });

    std::vector<std::string> varTypeIds;
    uint32_t maxPayloadSize = 0;
    uint32_t maxPayloadAlign = 1;
    std::vector<int32_t> u32Slots;
    std::vector<int32_t> u64Slots;
    bool unionValid = true;

    for (const auto &v : sortedVars) {
      const HirTypeDecl *vtd = prog.findType(v.type);
      if (!vtd) {
        addVtDiag(diags, "r01-value-nonvalue", "r01-values", "types",
                  "tagged_union '" + td.name + "' variant type '" + v.type + "' not found",
                  td.span);
        unionValid = false;
        break;
      }
      varTypeIds.push_back(vtd->id);
      TaggedUnionVariantMeta vm;
      vm.name = v.name;
      vm.tagValue = v.tagValue;
      vm.variantTypeId = vtd->id;
      vm.variantTypeName = vtd->name;

      uint32_t curSz = 0, maxAl = 1;
      size_t usedU32 = 0, usedU64 = 0;
      for (const auto &f : vtd->fields) {
        if (f.isStatic) continue;
        if (f.name == u.discriminantField) {
          if (f.type == "string") u.isStringDiscriminant = true;
          continue;
        }
        std::vector<std::pair<std::string, std::string>> leafDescs;
        std::set<std::string> leafVisiting;
        if (!collectVariantLeafDescs(f.type, prog, "", leafDescs, leafVisiting) || leafDescs.empty()) {
          addVtDiag(diags, "r01-value-nonvalue", "r01-values", "types",
                    "tagged_union '" + td.name + "' variant '" + vtd->name + "." + f.name +
                        "' has non-value/managed type '" + f.type + "'",
                    f.span.file.empty() ? td.span : f.span);
          unionValid = false;
          continue;
        }
        uint32_t fSz = 0, fAl = 1, fLeaves = 0;
        computeValueTypeMetrics(f.type, prog, fSz, fAl, fLeaves);
        curSz = alignUpU32(curSz, fAl) + fSz;
        if (fAl > maxAl) maxAl = fAl;

        std::vector<TaggedUnionLeafSlot> allocated;
        allocated.reserve(leafDescs.size());
        for (const auto &[lPath, lType] : leafDescs) {
          std::string wTy = slotWordTypeForScalar(lType);
          int32_t slotIdx = -1;
          if (wTy == "u64") {
            if (usedU64 < u64Slots.size()) slotIdx = u64Slots[usedU64];
            else {
              slotIdx = static_cast<int32_t>(u.slotTypes.size());
              u.slotTypes.push_back("u64");
              u64Slots.push_back(slotIdx);
            }
            usedU64++;
          } else {
            if (usedU32 < u32Slots.size()) slotIdx = u32Slots[usedU32];
            else {
              slotIdx = static_cast<int32_t>(u.slotTypes.size());
              u.slotTypes.push_back("u32");
              u32Slots.push_back(slotIdx);
            }
            usedU32++;
          }
          allocated.push_back({lPath, lType, slotIdx});
        }
        vm.fieldToSlot.push_back({f.name, allocated[0].slotIdx});
        vm.fieldTypes.push_back(f.type);
        vm.fieldLeaves.push_back(std::move(allocated));
      }
      vm.byteSize = alignUpU32(curSz, maxAl);
      vm.alignBytes = maxAl;
      if (vm.byteSize > maxPayloadSize) maxPayloadSize = vm.byteSize;
      if (vm.alignBytes > maxPayloadAlign) maxPayloadAlign = vm.alignBytes;

      size_t vIdx = u.variants.size();
      u.variantByTypeId[vm.variantTypeId] = vIdx;
      u.variantByName[vm.name] = vIdx;
      u.variantByTag[vm.tagValue] = vIdx;
      u.variants.push_back(std::move(vm));
    }

    if (!unionValid) continue;
    std::sort(varTypeIds.begin(), varTypeIds.end());
    u.unionTypeKey = joinParts(varTypeIds);
    uint32_t tagSz = (u.discriminantBits == 16) ? 2u : 1u;
    u.payloadAlign = maxPayloadAlign;
    u.payloadOffset = alignUpU32(tagSz, maxPayloadAlign);
    u.payloadSize = maxPayloadSize;
    uint32_t totalAl = std::max<uint32_t>(tagSz, maxPayloadAlign);
    u.totalSize = alignUpU32(u.payloadOffset + u.payloadSize, totalAl);
    u.soaRowStride = alignUpU32(u.totalSize, std::min<uint32_t>(nextPow2AtLeast(totalAl, 16u), 64u));

    size_t uIdx = outInfo.taggedUnions.size();
    outInfo.unionByTypeKey[u.unionTypeKey] = uIdx;
    for (const auto &vm : u.variants) outInfo.unionByVariantTypeId[vm.variantTypeId] = uIdx;
    outInfo.taggedUnions.push_back(std::move(u));
  }

  return diags.size() == initialDiags;
}

const FixedArrayLayoutMeta *findFieldFixedArray(llvm::StringRef ownerTypeId,
                                                llvm::StringRef fieldName,
                                                llvm::StringRef fieldType,
                                                const ValueTypesModuleInfo &info) {
  std::string key = ownerTypeId.str() + "." + fieldName.str();
  auto fit = info.fieldFixedArrays.find(key);
  if (fit != info.fieldFixedArrays.end()) return &fit->second;
  auto ait = info.fixedArrays.find(stripNullish(fieldType));
  if (ait != info.fixedArrays.end()) return &ait->second;
  return nullptr;
}

void enrichFieldJsonWithValueTypes(llvm::json::Object &fieldObj,
                                   llvm::StringRef ownerTypeId,
                                   llvm::StringRef fieldName,
                                   llvm::StringRef fieldType,
                                   const ValueTypesModuleInfo &info) {
  const FixedArrayLayoutMeta *found = findFieldFixedArray(ownerTypeId, fieldName, fieldType, info);
  if (!found) return;
  const auto &m = *found;
  const uint32_t effAlign = std::min<uint32_t>(std::max<uint32_t>(m.alignBytes, 1u), 16u);
  fieldObj["type"] = "fixed_blob";
  fieldObj["hirType"] = m.typeStr;
  fieldObj["kind"] = "fixed_array";
  fieldObj["elementType"] = m.elementType;
  fieldObj["count"] = static_cast<int64_t>(m.count);
  fieldObj["leafCount"] = static_cast<int64_t>(m.leafCount);
  fieldObj["byteSize"] = static_cast<int64_t>(m.byteSize);
  fieldObj["alignBytes"] = static_cast<int64_t>(effAlign);
  fieldObj["soaRowStride"] = static_cast<int64_t>(m.soaRowStride);
  fieldObj["storageKind"] = m.isFixedBlob ? "fixed_blob" : "soa_scalars";
  if (m.isFixedBlob) {
    fieldObj["fieldKind"] = "fixed_blob";
    fieldObj["fieldKindId"] = static_cast<int64_t>(kFixedBlobFieldKind);
  }
}

llvm::json::Object buildValueTypesJson(const ValueTypesModuleInfo &info) {
  llvm::json::Array faArr;
  for (const auto &[k, m] : info.fixedArrays) {
    faArr.push_back(llvm::json::Object{
        {"alignBytes", static_cast<int64_t>(m.alignBytes)},
        {"byteSize", static_cast<int64_t>(m.byteSize)},
        {"count", static_cast<int64_t>(m.count)},
        {"elementType", m.elementType},
        {"fieldKind", m.isFixedBlob ? "fixed_blob" : "soa_scalars"},
        {"leafCount", static_cast<int64_t>(m.leafCount)},
        {"soaRowStride", static_cast<int64_t>(m.soaRowStride)},
        {"type", k},
    });
  }
  llvm::json::Array tuArr;
  for (const auto &u : info.taggedUnions) {
    llvm::json::Array varsArr;
    for (const auto &vm : u.variants) {
      varsArr.push_back(llvm::json::Object{
          {"alignBytes", static_cast<int64_t>(vm.alignBytes)},
          {"byteSize", static_cast<int64_t>(vm.byteSize)},
          {"name", vm.name},
          {"tagValue", static_cast<int64_t>(vm.tagValue)},
          {"type", vm.variantTypeId},
      });
    }
    tuArr.push_back(llvm::json::Object{
        {"discriminantBits", static_cast<int64_t>(u.discriminantBits)},
        {"discriminantField", u.discriminantField},
        {"fieldKind", "fixed_blob"},
        {"name", u.unionName},
        {"payloadAlign", static_cast<int64_t>(u.payloadAlign)},
        {"payloadOffset", static_cast<int64_t>(u.payloadOffset)},
        {"payloadSize", static_cast<int64_t>(u.payloadSize)},
        {"soaRowStride", static_cast<int64_t>(u.soaRowStride)},
        {"synthType", u.synthTypeName},
        {"tagType", u.tagType},
        {"totalSize", static_cast<int64_t>(u.totalSize)},
        {"variants", std::move(varsArr)},
    });
  }
  return llvm::json::Object{
      {"fixedArrays", std::move(faArr)},
      {"taggedUnions", std::move(tuArr)},
  };
}

} // namespace tsfg::unified
