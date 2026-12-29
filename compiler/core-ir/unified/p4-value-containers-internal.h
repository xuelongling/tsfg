// SPDX-License-Identifier: MIT
// Internal shared declarations for Wave P4-2 container lowering.
#pragma once

#include "p4-value-containers.h"
#include "value-types-lower.h"
#include "verify-scratch-vec.h"
#include <algorithm>
#include <cstring>
#include <functional>
#include <map>
#include <set>

namespace tsfg::unified::p4i {

inline void addP4Diag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
               llvm::StringRef ruleId, std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = ruleId.str();
  d.phase = "types";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

inline std::string sanitizeP4Id(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '_') out.push_back(c);
    else out.push_back('_');
  }
  return out.empty() ? "t" : out;
}

inline std::vector<std::string> splitTopLevelArgs(llvm::StringRef inner) {
  std::vector<std::string> parts;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= inner.size(); ++i) {
    if (i < inner.size()) {
      char c = inner[i];
      if (c == '<' || c == '(' || c == '[') ++depth;
      else if (c == '>' || c == ')' || c == ']') --depth;
      else if (c == ',' && depth == 0) {
        parts.push_back(inner.slice(start, i).trim().str());
        start = i + 1;
      }
    } else {
      auto p = inner.slice(start, i).trim();
      if (!p.empty()) parts.push_back(p.str());
    }
  }
  return parts;
}

inline bool isValidP4MapKeyType(llvm::StringRef raw) {
  std::string s = stripNullish(raw);
  llvm::StringRef t = llvm::StringRef(s).trim();
  return isScalarType(t) || t == "fx32" || t == "fx64" || isHandleType(t);
}

// ============================================================================
// Compact HIR Builder Helpers
// ============================================================================

inline std::unique_ptr<HirExpr> mkLocal(const std::string &n, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "local"; e->name = n; e->type = ty; e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkUndef(const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "undef"; e->type = ty; e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkBool(bool v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "bool_lit"; e->type = "bool"; e->boolVal = v; e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkInt(const std::string &ty, uint64_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = ty; e->intVal = std::to_string(v); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "i32"; e->intVal = std::to_string(v); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp) { return mkInt("u32", v, sp); }
inline std::unique_ptr<HirExpr> mkU64(uint64_t v, const HirSpan &sp) { return mkInt("u64", v, sp); }
inline std::unique_ptr<HirExpr> mkFloat(const std::string &ty, const std::string &val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "float_lit"; e->type = ty; e->floatVal = val; e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkConv(const std::string &dst, const std::string &kind,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "convert"; e->type = dst; e->convKind = kind;
  e->left = std::move(src); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "binary"; e->op = op; e->type = ty;
  e->left = std::move(l); e->right = std::move(r); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkTern(const std::string &ty, std::unique_ptr<HirExpr> c,
                                std::unique_ptr<HirExpr> t, std::unique_ptr<HirExpr> f, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "ternary"; e->type = ty;
  e->cond = std::move(c); e->thenExpr = std::move(t); e->elseExpr = std::move(f); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name, const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "call"; e->target = target; e->name = name;
  e->op = name; e->type = retTy; e->args = std::move(args); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                                   const std::string &name, int32_t idx, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "prop_get"; e->ownerType = owner; e->name = name;
  e->fieldIndex = idx; e->type = ty; e->receiver = std::move(recv); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkPropSet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                                   const std::string &name, int32_t idx, const std::string &ty,
                                   std::unique_ptr<HirExpr> rhs, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "prop_set"; e->op = "="; e->ownerType = owner;
  e->name = name; e->fieldIndex = idx; e->type = ty; e->receiver = std::move(recv); e->right = std::move(rhs); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkElemGet(std::unique_ptr<HirExpr> recv, std::unique_ptr<HirExpr> idx,
                                   const std::string &elemTy, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "elem_get"; e->type = elemTy;
  e->receiver = std::move(recv); e->args.push_back(std::move(idx)); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkElemSet(std::unique_ptr<HirExpr> recv, std::unique_ptr<HirExpr> idx,
                                   std::unique_ptr<HirExpr> val, const std::string &elemTy, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "elem_set"; e->op = "="; e->type = elemTy;
  e->receiver = std::move(recv); e->args.push_back(std::move(idx)); e->args.push_back(std::move(val)); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkScratchAlloc(const std::string &elemTy, std::unique_ptr<HirExpr> lenExpr, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "scratch_op"; e->op = "alloc_span";
  e->ownerType = elemTy; e->type = "ScratchSpan<" + elemTy + ">";
  e->args.push_back(std::move(lenExpr)); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkScratchWrite(const std::string &op, std::unique_ptr<HirExpr> span,
                                        std::unique_ptr<HirExpr> off, std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "scratch_op"; e->op = op; e->type = "u32";
  e->receiver = std::move(span); e->args.push_back(std::move(off)); e->args.push_back(std::move(val)); e->span = sp; return e;
}
inline std::unique_ptr<HirExpr> mkScopeMark(const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "scratch_op"; e->op = "scope_mark"; e->type = "u64"; e->span = sp; return e;
}
inline HirStmt mkScopeRestore(const std::string &markName, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "scratch_op"; e->op = "scope_restore"; e->type = "void";
  e->receiver = mkLocal(markName, "u64", sp); e->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
inline HirStmt mkExprStmt(std::unique_ptr<HirExpr> e, const HirSpan &sp) {
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
inline HirStmt mkVar(const std::string &n, const std::string &ty, bool mut, std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s; s.kind = "var"; s.name = n; s.type = ty; s.mutableVar = mut; s.expr = std::move(init); s.span = sp; return s;
}
inline HirStmt mkAssign(const std::string &n, const std::string &ty, std::unique_ptr<HirExpr> rhs, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "assign"; e->op = "="; e->type = ty;
  e->left = mkLocal(n, ty, sp); e->right = std::move(rhs); e->span = sp;
  return mkExprStmt(std::move(e), sp);
}
inline HirStmt mkRet(std::unique_ptr<HirExpr> v, const HirSpan &sp) {
  HirStmt s; s.kind = "return"; s.expr = std::move(v); s.span = sp; return s;
}
inline HirStmt mkTrapBounds(const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "trap_bounds"; e->type = "void"; e->span = sp;
  return mkExprStmt(std::move(e), sp);
}
inline HirStmt mkIf(std::unique_ptr<HirExpr> c, std::vector<HirStmt> t, std::vector<HirStmt> f, const HirSpan &sp) {
  HirStmt s; s.kind = "if"; s.cond = std::move(c); s.thenStmts = std::move(t); s.elseStmts = std::move(f); s.span = sp; return s;
}
inline HirStmt mkWhile(std::unique_ptr<HirExpr> c, std::vector<HirStmt> body, const HirSpan &sp) {
  HirStmt s; s.kind = "while"; s.cond = std::move(c); s.body = std::move(body); s.span = sp; return s;
}
inline std::unique_ptr<HirExpr> mkDefaultScalarOrValue(llvm::StringRef rawTy, const HirProgram &prog, const HirSpan &sp) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (t == "bool" || t == "boolean") return mkBool(false, sp);
  if (t == "f16" || t == "f32" || t == "f64" || t == "number") return mkFloat(t.str(), "0.0", sp);
  if (isIntScalarType(t) || t == "fx32" || t == "fx64") return mkInt(t.str(), 0, sp);
  if (isHandleType(t)) return mkU64(0, sp);
  if (t == "Vec2f") {
    auto e = std::make_unique<HirExpr>(); e->kind = "vec_op"; e->op = "vec2f"; e->ownerType = "Vec2f"; e->type = "Vec2f";
    e->args.push_back(mkFloat("f32", "0.0", sp)); e->args.push_back(mkFloat("f32", "0.0", sp)); e->span = sp; return e;
  }
  if (t == "Vec3f") {
    auto e = std::make_unique<HirExpr>(); e->kind = "vec_op"; e->op = "vec3f"; e->ownerType = "Vec3f"; e->type = "Vec3f";
    for (int i = 0; i < 3; ++i) e->args.push_back(mkFloat("f32", "0.0", sp));
    e->span = sp; return e;
  }
  if (t == "Vec4f") {
    auto e = std::make_unique<HirExpr>(); e->kind = "vec_op"; e->op = "vec4f"; e->ownerType = "Vec4f"; e->type = "Vec4f";
    for (int i = 0; i < 4; ++i) e->args.push_back(mkFloat("f32", "0.0", sp));
    e->span = sp; return e;
  }
  if (t == "Quatf") {
    auto e = std::make_unique<HirExpr>(); e->kind = "vec_op"; e->op = "quatfIdentity"; e->ownerType = "Quatf"; e->type = "Quatf";
    e->span = sp; return e;
  }
  if (t == "Mat4f") {
    auto e = std::make_unique<HirExpr>(); e->kind = "vec_op"; e->op = "mat4fIdentity"; e->ownerType = "Mat4f"; e->type = "Mat4f";
    e->span = sp; return e;
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    auto o = std::make_unique<HirExpr>(); o->kind = "object_lit"; o->type = td->id; o->span = sp;
    for (const auto &f : td->fields) {
      if (!f.isStatic) o->props.push_back({f.name, mkDefaultScalarOrValue(f.type, prog, sp), false});
    }
    return o;
  }
  return mkUndef(t.str(), sp);
}

inline std::unique_ptr<HirExpr> cloneExpr(const HirExpr *e) {
  if (!e) return nullptr;
  auto out = std::make_unique<HirExpr>();
  out->kind = e->kind; out->type = e->type; out->op = e->op; out->name = e->name; out->target = e->target;
  out->intVal = e->intVal; out->floatVal = e->floatVal; out->floatBits = e->floatBits; out->boolVal = e->boolVal;
  out->strVal = e->strVal; out->codeUnits = e->codeUnits; out->envDepth = e->envDepth; out->envSlot = e->envSlot;
  out->fieldIndex = e->fieldIndex; out->vtableSlot = e->vtableSlot; out->ownerType = e->ownerType;
  out->left = cloneExpr(e->left.get()); out->right = cloneExpr(e->right.get());
  out->cond = cloneExpr(e->cond.get()); out->thenExpr = cloneExpr(e->thenExpr.get()); out->elseExpr = cloneExpr(e->elseExpr.get());
  out->receiver = cloneExpr(e->receiver.get());
  for (const auto &a : e->args) out->args.push_back(cloneExpr(a.get()));
  for (const auto &p : e->props) out->props.push_back({p.key, cloneExpr(p.value.get()), p.spread});
  out->prefix = e->prefix; out->optional = e->optional; out->delegate = e->delegate;
  out->typeArgs = e->typeArgs; out->convKind = e->convKind; out->span = e->span;
  return out;
}

inline std::vector<std::unique_ptr<HirExpr>> mkExpr1(std::unique_ptr<HirExpr> a) {
  std::vector<std::unique_ptr<HirExpr>> v;
  v.push_back(std::move(a));
  return v;
}

inline std::vector<HirStmt> mkStmt1(HirStmt a) {
  std::vector<HirStmt> v;
  v.push_back(std::move(a));
  return v;
}

struct LeafDesc {
  std::string path;   // "" for direct scalar/handle, ".x" / ".field" for composite
  std::string scalar; // fixed-width ScratchSpan-compatible scalar type
};

inline bool collectLeafDescs(llvm::StringRef rawType, const HirProgram &prog,
                      const std::string &prefix, std::vector<LeafDesc> &out,
                      std::set<std::string> &visiting) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (t.empty() || t == "void" || t == "undefined" || t == "null") return false;
  if (isScalarType(t)) {
    if (t == "boolean") out.push_back({prefix, "bool"});
    else if (t == "number") out.push_back({prefix, "f64"});
    else out.push_back({prefix, t.str()});
    return true;
  }
  if (isHandleType(t)) { out.push_back({prefix, "u64"}); return true; }
  if (t == "Vec2f") { out.push_back({prefix + ".x", "f32"}); out.push_back({prefix + ".y", "f32"}); return true; }
  if (t == "Vec3f") {
    out.push_back({prefix + ".x", "f32"}); out.push_back({prefix + ".y", "f32"}); out.push_back({prefix + ".z", "f32"});
    return true;
  }
  if (t == "Vec4f" || t == "Quatf") {
    out.push_back({prefix + ".x", "f32"}); out.push_back({prefix + ".y", "f32"});
    out.push_back({prefix + ".z", "f32"}); out.push_back({prefix + ".w", "f32"});
    return true;
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    if (td->kind != "value" && td->kind != "component") return false;
    if (!visiting.insert(td->id).second) return false;
    for (const auto &f : td->fields) {
      if (f.isStatic) continue;
      if (!collectLeafDescs(f.type, prog, prefix + "." + f.name, out, visiting)) {
        visiting.erase(td->id);
        return false;
      }
    }
    visiting.erase(td->id);
    return true;
  }
  return false;
}

inline bool leavesSupportScratch(const std::vector<LeafDesc> &leaves) {
  if (leaves.empty()) return false;
  for (const auto &lf : leaves) {
    int32_t ek = scratchElemKindFromType(lf.scalar);
    if (ek < 0 || ek == SCRATCH_ELEM_F16) return false;
  }
  return true;
}

inline std::string lookupSubFieldTy(const HirProgram &prog, llvm::StringRef ownerTy, llvm::StringRef name, int32_t &idxOut) {
  if (ownerTy == "Vec2f" || ownerTy == "Vec3f" || ownerTy == "Vec4f" || ownerTy == "Quatf") {
    idxOut = (name == "x") ? 0 : (name == "y") ? 1 : (name == "z") ? 2 : 3;
    return "f32";
  }
  if (const HirTypeDecl *td = prog.findType(ownerTy)) {
    for (const auto &f : td->fields) if (f.name == name) { idxOut = f.index; return f.type; }
  }
  idxOut = 0;
  return "u32";
}

inline std::unique_ptr<HirExpr> mkLeafRead(const HirProgram &prog, std::unique_ptr<HirExpr> base,
                                    llvm::StringRef baseTy, llvm::StringRef path, const HirSpan &sp) {
  llvm::StringRef cur = path;
  if (cur.starts_with(".")) cur = cur.drop_front(1);
  std::string curTy = stripNullish(baseTy);
  std::unique_ptr<HirExpr> ex = std::move(base);
  while (!cur.empty()) {
    auto [seg, rest] = cur.split('.');
    int32_t idx = 0;
    std::string nty = lookupSubFieldTy(prog, curTy, seg, idx);
    ex = mkPropGet(std::move(ex), curTy, seg.str(), idx, nty, sp);
    curTy = stripNullish(nty);
    cur = rest;
  }
  return ex;
}

inline std::unique_ptr<HirExpr> mkReconstructValue(const HirProgram &prog, llvm::StringRef rawTy,
                                            const std::vector<LeafDesc> &leaves, size_t &cursor,
                                            const std::function<std::unique_ptr<HirExpr>(const LeafDesc &)> &readFn,
                                            const HirSpan &sp) {
  std::string s = stripNullish(rawTy);
  llvm::StringRef t = llvm::StringRef(s).trim();
  if (isScalarType(t) || isHandleType(t)) {
    auto v = readFn(leaves[cursor++]);
    if (isHandleType(t)) return v;
    if (t == "boolean" && v->type != "bool") return mkConv("bool", "wrap", std::move(v), sp);
    if (t == "number" && v->type != "f64") return mkConv("f64", "wrap", std::move(v), sp);
    return v;
  }
  if (t == "Vec2f" || t == "Vec3f" || t == "Vec4f") {
    auto e = std::make_unique<HirExpr>();
    e->kind = "vec_op";
    e->op = (t == "Vec2f") ? "vec2f" : (t == "Vec3f") ? "vec3f" : "vec4f";
    e->ownerType = t.str(); e->type = t.str(); e->span = sp;
    int n = (t == "Vec2f") ? 2 : (t == "Vec3f") ? 3 : 4;
    for (int i = 0; i < n; ++i) e->args.push_back(readFn(leaves[cursor++]));
    return e;
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    auto o = std::make_unique<HirExpr>();
    o->kind = "object_lit"; o->type = td->id; o->span = sp;
    for (const auto &f : td->fields) {
      if (f.isStatic) continue;
      o->props.push_back({f.name, mkReconstructValue(prog, f.type, leaves, cursor, readFn, sp), false});
    }
    return o;
  }
  return mkUndef(t.str(), sp);
}

inline std::string normalizeKeyScalar(llvm::StringRef rawK) {
  std::string s = stripNullish(rawK);
  llvm::StringRef k = llvm::StringRef(s).trim();
  if (k == "boolean") return "bool";
  if (k == "number") return "f64";
  if (isHandleType(k)) return "u64";
  return k.str();
}

inline std::unique_ptr<HirExpr> mkKeyToU64(std::unique_ptr<HirExpr> k, llvm::StringRef keyTy, const HirSpan &sp) {
  std::string kt = normalizeKeyScalar(keyTy);
  if (kt == "u64" || kt == "usize") return k;
  if (kt == "i64" || kt == "isize") return mkConv("u64", "wrap", std::move(k), sp);
  if (kt == "bool") return mkTern("u64", std::move(k), mkU64(1, sp), mkU64(0, sp), sp);
  if (kt == "i8" || kt == "i16" || kt == "i32") {
    return mkConv("u64", "wrap", mkConv("i64", "checked", std::move(k), sp), sp);
  }
  if (kt == "u8" || kt == "u16" || kt == "u32") {
    return mkConv("u64", "wrap", std::move(k), sp);
  }
  if (kt == "f32" || kt == "f16") {
    auto f = (kt == "f16") ? mkConv("f32", "checked", std::move(k), sp) : std::move(k);
    // Normalize -0.0 -> 0 and NaN -> canonical quiet NaN bits.
    auto isZero = mkBin("===", "bool", cloneExpr(f.get()), mkFloat("f32", "0.0", sp), sp);
    auto isNan = mkBin("!==", "bool", cloneExpr(f.get()), cloneExpr(f.get()), sp);
    auto bits = mkConv("u64", "wrap", mkConv("u32", "reinterpret", std::move(f), sp), sp);
    return mkTern("u64", std::move(isZero), mkU64(0, sp),
                  mkTern("u64", std::move(isNan), mkU64(0x7fc00000ULL, sp), std::move(bits), sp), sp);
  }
  // f64
  auto isZero = mkBin("===", "bool", cloneExpr(k.get()), mkFloat("f64", "0.0", sp), sp);
  auto isNan = mkBin("!==", "bool", cloneExpr(k.get()), cloneExpr(k.get()), sp);
  auto bits = mkConv("u64", "reinterpret", std::move(k), sp);
  return mkTern("u64", std::move(isZero), mkU64(0, sp),
                mkTern("u64", std::move(isNan), mkU64(0x7ff8000000000000ULL, sp), std::move(bits), sp), sp);
}

inline std::unique_ptr<HirExpr> mkKeyEq(std::unique_ptr<HirExpr> a, std::unique_ptr<HirExpr> b,
                                 llvm::StringRef keyTy, const HirSpan &sp) {
  std::string kt = normalizeKeyScalar(keyTy);
  if (kt == "f16" || kt == "f32" || kt == "f64") {
    auto eq = mkBin("===", "bool", cloneExpr(a.get()), cloneExpr(b.get()), sp);
    auto nanA = mkBin("!==", "bool", cloneExpr(a.get()), std::move(a), sp);
    auto nanB = mkBin("!==", "bool", cloneExpr(b.get()), std::move(b), sp);
    return mkBin("||", "bool", std::move(eq), mkBin("&&", "bool", std::move(nanA), std::move(nanB), sp), sp);
  }
  return mkBin("===", "bool", std::move(a), std::move(b), sp);
}

struct P4ContainerInfo {
  std::string rawType;
  std::string kind; // SmallVec | FixedMap | FixedSet | BitSet
  std::string elemOrKey;
  std::string valTy;
  uint32_t cap = 0;
  uint32_t wordCount = 0;
  std::string synthTypeId;
  std::string synthTypeName;
  std::vector<LeafDesc> valLeaves;
};


struct P4Lowerer {
  HirProgram &prog;
  std::vector<HirDiagnostic> &diags;
  std::map<std::string, P4ContainerInfo> containers;
  std::vector<HirFunction> helpers;
  std::set<std::string> createdHelpers;
  int32_t nextTypeId = 5000;
  uint32_t tmpSeq = 0;

  struct ScratchLocal {
    std::string varName;
    const P4ContainerInfo *info = nullptr;
    std::string markName;
    std::string lenOrSizeName;
    std::string statesName;
    std::string keysName;
    std::vector<std::string> dataSpanNames;
    bool inScope = true;
  };

  struct SlotArrayRef {
    std::string localName;
    std::string type;
    std::string ownerType;
    std::string fieldName;
    int32_t fieldIndex = -1;
    std::unique_ptr<HirExpr> load(const HirSpan &sp) const {
      if (!ownerType.empty()) {
        return mkPropGet(mkLocal(localName, ownerType, sp), ownerType, fieldName, fieldIndex, type, sp);
      }
      return mkLocal(localName, type, sp);
    }
  };

  std::string ensureHashHelper(llvm::StringRef keyTy, const HirSpan &sp);
  std::string ensurePopcnt64(const HirSpan &sp);
  std::string ensureCtz64(const HirSpan &sp);
  const P4ContainerInfo *ensureContainerType(llvm::StringRef rawType, const HirSpan &sp);
  std::unique_ptr<HirExpr> mkZeroArrayLoop(const std::string &elemTy, uint32_t count, const std::string &idKey, const HirSpan &sp);
  std::string ensureStructNewHelper(const P4ContainerInfo &ci, const HirSpan &sp);
  void appendBackwardShiftDelete(std::vector<HirStmt> &body, llvm::StringRef keyTy, uint32_t cap,
                                 const SlotArrayRef &statesRef,
                                 const SlotArrayRef &keysRef,
                                 const std::vector<SlotArrayRef> &valRefs,
                                 const std::string &hashId, const HirSpan &sp);
  std::string ensureStructMethod(const P4ContainerInfo &ci, llvm::StringRef op, const HirSpan &sp);
  std::string ensureScratchMapSetHelper(const P4ContainerInfo &ci, llvm::StringRef op, const HirSpan &sp);
  std::string ensureScratchBitSetHelper(const P4ContainerInfo &ci, llvm::StringRef op, const HirSpan &sp);

  bool isContainerNewExpr(const HirExpr *e, std::string &typeOut) const;
  void scanLocalEscapeExpr(const HirExpr *e, const std::string &name, bool isDirectRecv,
                           bool isBitSetArg, bool &escaped,
                           std::set<std::string> &bitSetPeers,
                           const std::map<std::string, const P4ContainerInfo *> &cands,
                           bool unsafeBranch) const;
  void scanLocalEscapeStmt(const HirStmt &s, const std::string &name,
                           bool &escaped, std::set<std::string> &bitSetPeers,
                           const std::map<std::string, const P4ContainerInfo *> &cands,
                           bool &returnsStrViewShadow) const;
  void scanLocalEscapeStmts(const std::vector<HirStmt> &stmts, const std::string &name,
                            bool &escaped, std::set<std::string> &bitSetPeers,
                            const std::map<std::string, const P4ContainerInfo *> &cands,
                            bool &returnsStrViewShadow) const;
  std::string normOp(llvm::StringRef op, llvm::StringRef name);
  void rewriteExprPath1(std::unique_ptr<HirExpr> &e);
  struct FormBHandle {
    void *ptr = nullptr;
    void (*deleter)(void *) = nullptr;
  };
  bool isFormBContainerFn(const HirFunction &fn) const;
  void rewriteFormBBlock(std::vector<HirStmt> &stmts,
                         std::map<std::string, FormBHandle> &activeFormB);

  void rewriteBlock(std::vector<HirStmt> &stmts, bool allowScratch, bool inTry,
                    std::map<std::string, ScratchLocal> &activeScratch,
                    std::vector<std::string> &fnMarks,
                    std::vector<std::string> &breakMarks,
                    std::vector<std::string> &continueMarks,
                    std::vector<std::string> &throwMarks,
                    std::vector<std::pair<std::string, bool>> &markOrder);
};

} // namespace tsfg::unified::p4i
