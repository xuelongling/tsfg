// SPDX-License-Identifier: MIT
// Wave P4-3 `VersionedCodec<T>` ("TSFGVC01"): snapshot, schema hash, helpers, and encoder.
// Wire format (little-endian):
//   Header (24 B): magic[8]="TSFGVC01", u32 version=1, u32 field_count, u64 schema_hash
//   Per field: u32 field_id_hash (FNV-1a 32), u8 wire_kind, u8 reserved, u16 reserved,
//              u32 byte_len, followed immediately by `byte_len` payload bytes.
#include "schema-codec-versioned-internal.h"

namespace tsfg::unified::vci {

uint32_t fnv1a32(llvm::StringRef s) {
  uint32_t h = 2166136261u;
  for (char c : s) { h ^= static_cast<uint8_t>(c); h *= 16777619u; }
  return h;
}
uint64_t fnv1a64Init() { return 14695981039346656037ULL; }
void fnv1a64Feed(uint64_t &h, llvm::StringRef s) {
  for (char c : s) { h ^= static_cast<uint8_t>(c); h *= 1099511628211ULL; }
}
void fnv1a64FeedByte(uint64_t &h, char c) { h ^= static_cast<uint8_t>(c); h *= 1099511628211ULL; }
std::string toHex16(uint64_t v) {
  static const char kHex[] = "0123456789abcdef";
  std::string out(16, '0');
  for (int i = 15; i >= 0; --i) { out[static_cast<size_t>(i)] = kHex[v & 0xFu]; v >>= 4; }
  return out;
}
void addVcDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
               std::string msg, const HirSpan &span) {
  HirDiagnostic d; d.code = code.str(); d.ruleId = "r03-codec"; d.phase = "semantic";
  d.severity = "error"; d.message = std::move(msg); d.span = span;
  diags.push_back(std::move(d));
}
std::string sanitizeVcId(llvm::StringRef s) {
  std::string out; out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '_') out.push_back(c);
    else out.push_back('_');
  }
  return out.empty() ? "t" : out;
}
uint32_t scalarWireWidth(VcWireKind wk) {
  switch (wk) {
  case VC_KIND_BOOL: case VC_KIND_I8: case VC_KIND_U8: return 1u;
  case VC_KIND_I16: case VC_KIND_U16: case VC_KIND_F16: return 2u;
  case VC_KIND_I32: case VC_KIND_U32: case VC_KIND_F32: case VC_KIND_FX32: return 4u;
  case VC_KIND_I64: case VC_KIND_U64: case VC_KIND_F64: case VC_KIND_FX64:
  case VC_KIND_HANDLE: case VC_KIND_VEC2F: case VC_KIND_VEC2FX: return 8u;
  case VC_KIND_VEC3F: case VC_KIND_VEC3FX: return 12u;
  case VC_KIND_VEC4F: case VC_KIND_QUATF: return 16u;
  case VC_KIND_MAT4F: return 64u;
  default: return 0u;
  }
}
bool canLosslesslyWiden(VcWireKind src, VcWireKind dst) {
  if (src == VC_KIND_I8) return dst == VC_KIND_I16 || dst == VC_KIND_I32 || dst == VC_KIND_I64;
  if (src == VC_KIND_I16) return dst == VC_KIND_I32 || dst == VC_KIND_I64;
  if (src == VC_KIND_I32) return dst == VC_KIND_I64;
  if (src == VC_KIND_U8) {
    return dst == VC_KIND_U16 || dst == VC_KIND_I16 || dst == VC_KIND_U32 ||
           dst == VC_KIND_I32 || dst == VC_KIND_U64 || dst == VC_KIND_I64;
  }
  if (src == VC_KIND_U16) {
    return dst == VC_KIND_U32 || dst == VC_KIND_I32 || dst == VC_KIND_U64 || dst == VC_KIND_I64;
  }
  if (src == VC_KIND_U32) return dst == VC_KIND_U64 || dst == VC_KIND_I64;
  if (src == VC_KIND_F32) return dst == VC_KIND_F64;
  if (src == VC_KIND_FX32) return dst == VC_KIND_FX64;
  return false;
}
std::vector<VcWireKind> wideningSourcesFor(VcWireKind dst) {
  std::vector<VcWireKind> out;
  for (uint8_t k = 1; k <= 28; ++k) {
    auto sk = static_cast<VcWireKind>(k);
    if (canLosslesslyWiden(sk, dst)) out.push_back(sk);
  }
  return out;
}
std::string normalizeFxStr(llvm::StringRef t) {
  if (t == "fx32") return "i32";
  if (t == "fx64") return "i64";
  return t.str();
}

std::unique_ptr<HirExpr> mkLocal(const std::string &n, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "local"; e->name = n; e->type = ty; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkBool(bool v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "bool_lit"; e->type = "bool"; e->boolVal = v; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "i32"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkI64(int64_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "i64"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "u32"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkU64(uint64_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "u64"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkIntTy(const std::string &ty, int64_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = ty; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkStr(const std::string &s, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "str_lit"; e->type = "string"; e->strVal = s; e->codeUnits = utf8ToUtf16(s); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "binary"; e->op = op; e->type = ty;
  e->left = std::move(l); e->right = std::move(r); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkConv(const std::string &dst, const std::string &k,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "convert"; e->type = dst; e->convKind = k;
  e->left = std::move(src); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                                   const std::string &n, int32_t idx, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "prop_get"; e->ownerType = owner; e->name = n;
  e->fieldIndex = idx; e->type = ty; e->receiver = std::move(recv); e->span = sp; return e;
}
HirStmt mkPropSet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                  const std::string &n, int32_t idx, const std::string &ty,
                  std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "prop_set"; e->op = "="; e->ownerType = owner;
  e->name = n; e->fieldIndex = idx; e->type = ty; e->receiver = std::move(recv); e->right = std::move(val); e->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
HirStmt mkVar(const std::string &n, const std::string &ty, bool mut,
              std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s; s.kind = "var"; s.name = n; s.type = ty; s.mutableVar = mut; s.expr = std::move(init); s.span = sp; return s;
}
HirStmt mkAssign(const std::string &n, const std::string &ty,
                 std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "assign"; e->op = "="; e->type = ty;
  e->left = mkLocal(n, ty, sp); e->right = std::move(val); e->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
HirStmt mkRet(std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  HirStmt s; s.kind = "return"; s.expr = std::move(val); s.span = sp; return s;
}
HirStmt mkTrapBounds(const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "trap_bounds"; e->type = "void"; e->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
std::unique_ptr<HirExpr> mkByteOp(const std::string &op, const std::string &retTy,
                                  std::unique_ptr<HirExpr> recv,
                                  std::unique_ptr<HirExpr> arg, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "byte_op"; e->op = op; e->type = retTy;
  e->receiver = std::move(recv); if (arg) e->args.push_back(std::move(arg)); e->span = sp; return e;
}
HirStmt mkWr(const std::string &op, std::unique_ptr<HirExpr> arg, const HirSpan &sp) {
  HirStmt s; s.kind = "expr"; s.span = sp;
  s.expr = mkByteOp(op, "void", mkLocal("w", "ByteWriter", sp), std::move(arg), sp);
  return s;
}
std::unique_ptr<HirExpr> mkVecOp(const std::string &op, const std::string &ownerTy,
                                 std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "vec_op"; e->op = op; e->ownerType = ownerTy; e->type = ownerTy;
  e->args = std::move(args); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkMath1(const std::string &op, const std::string &retTy,
                                 std::unique_ptr<HirExpr> a, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "math_op"; e->op = op; e->name = op; e->type = retTy;
  e->args.push_back(std::move(a)); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkMath2(const std::string &op, const std::string &retTy,
                                 std::unique_ptr<HirExpr> a, std::unique_ptr<HirExpr> b, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "math_op"; e->op = op; e->name = op; e->type = retTy;
  e->args.push_back(std::move(a)); e->args.push_back(std::move(b)); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name,
                                const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "call"; e->target = target; e->name = name;
  e->op = name; e->type = retTy; e->args = std::move(args); e->span = sp; return e;
}

namespace {

bool exprHasThisRef(const HirExpr *e) {
  if (!e) return false;
  if (e->kind == "this") return true;
  if (exprHasThisRef(e->left.get()) || exprHasThisRef(e->right.get()) ||
      exprHasThisRef(e->cond.get()) || exprHasThisRef(e->thenExpr.get()) ||
      exprHasThisRef(e->elseExpr.get()) || exprHasThisRef(e->receiver.get())) return true;
  for (const auto &a : e->args) if (exprHasThisRef(a.get())) return true;
  for (const auto &p : e->props) if (exprHasThisRef(p.value.get())) return true;
  return false;
}

std::unique_ptr<HirExpr> cloneAndNormalizeDefault(const HirExpr *e, const HirSpan &sp) {
  if (!e) return nullptr;
  if (e->kind == "math_op" && !e->args.empty()) {
    if (e->op == "fx32FromRaw" || e->op == "fx64FromRaw") return cloneAndNormalizeDefault(e->args[0].get(), sp);
    if (e->op == "fx32FromI32") return mkBin("<<", "i32", cloneAndNormalizeDefault(e->args[0].get(), sp), mkI32(16, sp), sp);
    if (e->op == "fx64FromI64") return mkBin("<<", "i64", cloneAndNormalizeDefault(e->args[0].get(), sp), mkI64(32, sp), sp);
  }
  auto out = std::make_unique<HirExpr>();
  out->kind = e->kind; out->type = normalizeFxStr(e->type); out->op = e->op; out->name = e->name;
  out->target = e->target; out->intVal = e->intVal; out->floatVal = e->floatVal; out->floatBits = e->floatBits;
  out->boolVal = e->boolVal; out->strVal = e->strVal; out->codeUnits = e->codeUnits;
  out->envDepth = e->envDepth; out->envSlot = e->envSlot; out->fieldIndex = e->fieldIndex;
  out->vtableSlot = e->vtableSlot; out->ownerType = normalizeFxStr(e->ownerType);
  out->left = cloneAndNormalizeDefault(e->left.get(), sp);
  out->right = cloneAndNormalizeDefault(e->right.get(), sp);
  out->cond = cloneAndNormalizeDefault(e->cond.get(), sp);
  out->thenExpr = cloneAndNormalizeDefault(e->thenExpr.get(), sp);
  out->elseExpr = cloneAndNormalizeDefault(e->elseExpr.get(), sp);
  out->receiver = cloneAndNormalizeDefault(e->receiver.get(), sp);
  for (const auto &a : e->args) out->args.push_back(cloneAndNormalizeDefault(a.get(), sp));
  for (const auto &p : e->props) out->props.push_back({p.key, cloneAndNormalizeDefault(p.value.get(), sp), p.spread});
  out->prefix = e->prefix; out->optional = e->optional; out->delegate = e->delegate;
  out->typeArgs = e->typeArgs; out->convKind = e->convKind; out->span = sp;
  return out;
}

bool isVersionedCodecCall(const HirExpr *e) {
  return e && e->kind == "call" &&
         (e->target == "builtin:VersionedCodec.encode" ||
          e->target == "builtin:VersionedCodec.decode" ||
          e->target == "builtin:VersionedCodec.schemaHash");
}
bool exprHasVc(const HirExpr *e) {
  if (!e) return false;
  if (isVersionedCodecCall(e)) return true;
  if (exprHasVc(e->left.get()) || exprHasVc(e->right.get()) || exprHasVc(e->cond.get()) ||
      exprHasVc(e->thenExpr.get()) || exprHasVc(e->elseExpr.get()) || exprHasVc(e->receiver.get())) return true;
  for (const auto &a : e->args) if (exprHasVc(a.get())) return true;
  for (const auto &p : e->props) if (exprHasVc(p.value.get())) return true;
  return false;
}
bool stmtsHaveVc(const std::vector<HirStmt> &stmts);
bool stmtHasVc(const HirStmt &s) {
  if (exprHasVc(s.expr.get()) || exprHasVc(s.cond.get()) || exprHasVc(s.update.get())) return true;
  if (s.init && stmtHasVc(*s.init)) return true;
  if (stmtsHaveVc(s.thenStmts) || stmtsHaveVc(s.elseStmts) || stmtsHaveVc(s.body) ||
      stmtsHaveVc(s.catchBody) || stmtsHaveVc(s.finallyBody)) return true;
  for (const auto &c : s.cases) if (exprHasVc(c.test.get()) || stmtsHaveVc(c.body)) return true;
  return false;
}
bool stmtsHaveVc(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) if (stmtHasVc(s)) return true;
  return false;
}

} // namespace

std::unique_ptr<HirExpr> mkVcDefaultValue(const std::string &ty, const HirProgram &prog,
                                          const HirSpan &sp, std::set<std::string> &visiting) {
  std::string t = stripNullish(ty);
  if (t == "bool" || t == "boolean") return mkBool(false, sp);
  if (t == "f16" || t == "f32" || t == "f64" || t == "number") {
    auto e = std::make_unique<HirExpr>(); e->kind = "float_lit"; e->type = t; e->floatVal = "0.0"; e->span = sp; return e;
  }
  if (isIntScalarType(t) || t == "fx32" || t == "fx64") return mkIntTy(normalizeFxStr(t), 0, sp);
  if (isHandleType(t)) return mkU64(0, sp);
  if (t == "string") return mkStr("", sp);
  if (t == "Vec2f" || t == "Vec3f" || t == "Vec4f") {
    int n = (t == "Vec2f") ? 2 : (t == "Vec3f" ? 3 : 4);
    std::vector<std::unique_ptr<HirExpr>> a;
    for (int i = 0; i < n; ++i) {
      auto z = std::make_unique<HirExpr>(); z->kind = "float_lit"; z->type = "f32"; z->floatVal = "0.0"; z->span = sp;
      a.push_back(std::move(z));
    }
    return mkVecOp(t == "Vec2f" ? "vec2f" : (t == "Vec3f" ? "vec3f" : "vec4f"), t, std::move(a), sp);
  }
  if (t == "Quatf") return mkVecOp("quatfIdentity", "Quatf", {}, sp);
  if (t == "Mat4f") return mkVecOp("mat4fIdentity", "Mat4f", {}, sp);
  std::string elem; uint32_t n = 0;
  if (parseFixedArrayType(t, elem, n)) {
    auto a = std::make_unique<HirExpr>(); a->kind = "array_lit"; a->type = t; a->span = sp;
    for (uint32_t i = 0; i < n; ++i) a->args.push_back(mkVcDefaultValue(elem, prog, sp, visiting));
    return a;
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    if (!visiting.insert(td->id).second) {
      auto u = std::make_unique<HirExpr>(); u->kind = "undef"; u->type = ty; u->span = sp; return u;
    }
    std::unique_ptr<HirExpr> res;
    if (td->kind == "tagged_union" && !td->variants.empty()) {
      const auto &v0 = td->variants[0];
      if (const HirTypeDecl *vtd = prog.findType(v0.type)) {
        auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = vtd->id; obj->span = sp;
        for (const auto &f : vtd->fields) {
          if (f.isStatic) continue;
          if (f.name == td->discriminantField && td->discriminantField != "$tag") {
            obj->props.push_back({f.name, f.type == "string" ? mkStr(v0.name, sp) : mkIntTy(f.type, v0.tagValue, sp), false});
          } else {
            obj->props.push_back({f.name, mkVcDefaultValue(f.type, prog, sp, visiting), false});
          }
        }
        res = std::move(obj);
      }
    } else if (td->kind == "value" || td->kind == "component" || td->kind == "interface" || td->kind == "struct_lit") {
      auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = td->id; obj->span = sp;
      for (const auto &f : td->fields) {
        if (f.isStatic) continue;
        obj->props.push_back({f.name, (f.defaultVal && !exprHasThisRef(f.defaultVal.get()))
                                          ? cloneAndNormalizeDefault(f.defaultVal.get(), sp)
                                          : mkVcDefaultValue(f.type, prog, sp, visiting), false});
      }
      res = std::move(obj);
    }
    visiting.erase(td->id);
    if (res) return res;
  }
  auto u = std::make_unique<HirExpr>(); u->kind = "undef"; u->type = ty; u->span = sp; return u;
}

std::unique_ptr<HirExpr> mkVcFieldDefault(const HirField &f, const HirProgram &prog, const HirSpan &sp) {
  if (f.defaultVal && !exprHasThisRef(f.defaultVal.get())) return cloneAndNormalizeDefault(f.defaultVal.get(), sp);
  std::set<std::string> visiting;
  return mkVcDefaultValue(f.type, prog, sp, visiting);
}

const HirTypeDecl *resolveVcTargetType(const HirProgram &prog,
                                       const ValueTypesModuleInfo &vtInfo,
                                       llvm::StringRef raw) {
  std::string s = stripNullish(raw);
  if (const HirTypeDecl *td = prog.findType(s)) return td;
  if (s.find('|') != std::string::npos) {
    std::vector<std::string> parts;
    llvm::StringRef rem(s);
    while (!rem.empty()) {
      auto [h, tail] = rem.split('|');
      std::string p = h.trim().str();
      if (!p.empty()) parts.push_back(std::move(p));
      rem = tail;
    }
    std::sort(parts.begin(), parts.end());
    std::string key;
    for (size_t i = 0; i < parts.size(); ++i) { if (i) key.push_back('|'); key += parts[i]; }
    auto it = vtInfo.unionByTypeKey.find(key);
    if (it != vtInfo.unionByTypeKey.end()) return prog.findType(vtInfo.taggedUnions[it->second].unionId);
    for (const auto &td : prog.types) {
      if (td.kind != "tagged_union" || td.variants.size() != parts.size()) continue;
      std::vector<std::string> vts;
      for (const auto &v : td.variants) vts.push_back(v.type);
      std::sort(vts.begin(), vts.end());
      if (vts == parts) return &td;
    }
  }
  return nullptr;
}

std::string VcLowerer::fresh(const char *pfx) { return std::string(pfx) + "_" + std::to_string(tmpSeq++); }

void VcLowerer::ensureFxVecType(llvm::StringRef name) {
  if (prog.findType(name)) return;
  HirTypeDecl td; td.id = name.str(); td.name = name.str(); td.kind = "value"; td.numericTypeId = ++nextTypeId;
  td.fields.push_back({"x", "i32", 0, true, false, false, nullptr});
  td.fields.push_back({"y", "i32", 1, true, false, false, nullptr});
  if (name == "Vec3fx") td.fields.push_back({"z", "i32", 2, true, false, false, nullptr});
  prog.types.push_back(std::move(td));
  prog.buildIndexes();
}

std::string VcLowerer::fieldLogicalType(const HirTypeDecl &owner, const HirField &f) const {
  if (snap && snap->captured) {
    auto oit = snap->fieldLogicalTypes.find(owner.id);
    if (oit != snap->fieldLogicalTypes.end()) {
      auto fit = oit->second.find(f.name);
      if (fit != oit->second.end() && !fit->second.empty()) return fit->second;
    }
  }
  return f.type;
}

VcWireKind VcLowerer::classifyWireKind(llvm::StringRef logTy, llvm::StringRef runTy) const {
  std::string lt = stripNullish(logTy), rt = stripNullish(runTy);
  if (lt == "bool" || lt == "boolean") return VC_KIND_BOOL;
  if (lt == "i8") return VC_KIND_I8;
  if (lt == "u8") return VC_KIND_U8;
  if (lt == "i16") return VC_KIND_I16;
  if (lt == "u16") return VC_KIND_U16;
  if (lt == "f16") return VC_KIND_F16;
  if (lt == "i32") return VC_KIND_I32;
  if (lt == "u32") return VC_KIND_U32;
  if (lt == "i64" || lt == "isize") return VC_KIND_I64;
  if (lt == "u64" || lt == "usize") return VC_KIND_U64;
  if (lt == "f32") return VC_KIND_F32;
  if (lt == "f64" || lt == "number") return VC_KIND_F64;
  if (lt == "fx32") return VC_KIND_FX32;
  if (lt == "fx64") return VC_KIND_FX64;
  if (lt == "string") return VC_KIND_STRING;
  if (isHandleType(lt) || isHandleType(rt)) return VC_KIND_HANDLE;
  if (lt == "Vec2f") return VC_KIND_VEC2F;
  if (lt == "Vec3f") return VC_KIND_VEC3F;
  if (lt == "Vec4f") return VC_KIND_VEC4F;
  if (lt == "Quatf") return VC_KIND_QUATF;
  if (lt == "Mat4f") return VC_KIND_MAT4F;
  if (lt == "Vec2fx") return VC_KIND_VEC2FX;
  if (lt == "Vec3fx") return VC_KIND_VEC3FX;
  std::string p4Kind; std::vector<std::string> p4Args; int64_t p4Cap = 0; bool p4Valid = false;
  if (parseP4ContainerType(lt, p4Kind, p4Args, p4Cap, p4Valid) && p4Valid) {
    if (p4Kind == "SmallVec") return VC_KIND_SMALL_VEC;
    if (p4Kind == "BitSet") return VC_KIND_BIT_SET;
  }
  std::string elem; uint32_t n = 0;
  if (parseFixedArrayType(lt, elem, n) || parseFixedArrayType(rt, elem, n)) return VC_KIND_FIXED_ARRAY;
  if (const HirTypeDecl *td = resolveVcTargetType(prog, vtInfo, rt)) {
    if (td->kind == "tagged_union") return VC_KIND_TAGGED_UNION;
    if (td->kind == "value" || td->kind == "component" || td->kind == "struct_lit" || td->kind == "interface") {
      return VC_KIND_STRUCT;
    }
  }
  return VC_KIND_NONE;
}

std::string VcLowerer::canonicalTypeSig(llvm::StringRef logTy, llvm::StringRef runTy,
                                        std::set<std::string> &visiting, const HirSpan &sp) {
  std::string lt = stripNullish(logTy), rt = stripNullish(runTy);
  if (lt == "boolean") return "bool";
  if (lt == "number") return "f64";
  if (lt == "isize") return "i64";
  if (lt == "usize") return "u64";
  if (isHandleType(lt) || isHandleType(rt)) return "Handle";
  if (lt == "bool" || lt == "i8" || lt == "u8" || lt == "i16" || lt == "u16" ||
      lt == "f16" || lt == "i32" || lt == "u32" || lt == "i64" || lt == "u64" ||
      lt == "f32" || lt == "f64" || lt == "fx32" || lt == "fx64" || lt == "string" ||
      lt == "Vec2f" || lt == "Vec3f" || lt == "Vec4f" || lt == "Quatf" ||
      lt == "Mat4f" || lt == "Vec2fx" || lt == "Vec3fx") return lt;
  std::string p4Kind; std::vector<std::string> p4Args; int64_t p4Cap = 0; bool p4Valid = false;
  if (parseP4ContainerType(lt, p4Kind, p4Args, p4Cap, p4Valid) && p4Valid) {
    if (p4Kind == "BitSet") return "BitSet<" + std::to_string(p4Cap) + ">";
    if (p4Kind == "SmallVec") {
      std::string runElem = p4Args[0];
      if (const HirTypeDecl *svTd = prog.findType(rt)) {
        for (const auto &sf : svTd->fields) {
          if (sf.name == "data") { uint32_t d = 0; (void)parseFixedArrayType(sf.type, runElem, d); break; }
        }
      }
      return "SmallVec<" + canonicalTypeSig(p4Args[0], runElem, visiting, sp) + "," + std::to_string(p4Cap) + ">";
    }
  }
  std::string logElem, runElem; uint32_t logN = 0, runN = 0;
  if (parseFixedArrayType(lt, logElem, logN)) {
    runElem = logElem; (void)parseFixedArrayType(rt, runElem, runN);
    return "FixedArray<" + canonicalTypeSig(logElem, runElem, visiting, sp) + "," + std::to_string(logN) + ">";
  }
  if (const HirTypeDecl *td = resolveVcTargetType(prog, vtInfo, rt)) {
    uint64_t h = computeTypeSchemaHash(*td, "", visiting, sp);
    return (td->kind == "tagged_union" ? "union:" : "struct:") + toHex16(h);
  }
  return lt;
}

uint64_t VcLowerer::computeTypeSchemaHash(const HirTypeDecl &td, llvm::StringRef skipField,
                                          std::set<std::string> &visiting, const HirSpan &sp) {
  if (!visiting.insert(td.id).second) {
    addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec does not support cyclic type '" + td.name + "'", sp);
    return 0;
  }
  uint64_t h = fnv1a64Init();
  if (td.kind == "tagged_union") {
    fnv1a64Feed(h, "TSFGVC01:union\n");
    std::vector<const HirUnionVariant *> vars;
    for (const auto &v : td.variants) vars.push_back(&v);
    std::sort(vars.begin(), vars.end(), [](const HirUnionVariant *a, const HirUnionVariant *b) { return a->name < b->name; });
    for (const HirUnionVariant *v : vars) {
      fnv1a64Feed(h, v->name); fnv1a64FeedByte(h, '=');
      if (const HirTypeDecl *vtd = prog.findType(v->type)) {
        fnv1a64Feed(h, toHex16(computeTypeSchemaHash(*vtd, td.discriminantField, visiting, sp)));
      } else fnv1a64Feed(h, v->type);
      fnv1a64FeedByte(h, '\n');
    }
  } else {
    fnv1a64Feed(h, "TSFGVC01:struct\n");
    std::vector<const HirField *> fields;
    for (const auto &f : td.fields) {
      if (f.isStatic || (!skipField.empty() && f.name == skipField)) continue;
      fields.push_back(&f);
    }
    std::sort(fields.begin(), fields.end(), [](const HirField *a, const HirField *b) { return a->name < b->name; });
    for (const HirField *f : fields) {
      fnv1a64Feed(h, f->name); fnv1a64FeedByte(h, ':');
      fnv1a64Feed(h, canonicalTypeSig(fieldLogicalType(td, *f), f->type, visiting, sp));
      fnv1a64FeedByte(h, '\n');
    }
  }
  visiting.erase(td.id);
  return h;
}

std::pair<std::string, std::string> VcLowerer::resolveArrayElemPair(llvm::StringRef logTy, llvm::StringRef runTy) const {
  std::string logElem, runElem; uint32_t logN = 0, runN = 0;
  if (parseFixedArrayType(stripNullish(logTy), logElem, logN)) {
    runElem = logElem; (void)parseFixedArrayType(stripNullish(runTy), runElem, runN);
    return {logElem, runElem};
  }
  if (parseFixedArrayType(stripNullish(runTy), runElem, runN)) return {runElem, runElem};
  return {"", ""};
}

std::pair<std::string, std::string> VcLowerer::resolveSmallVecElemPair(llvm::StringRef logTy, llvm::StringRef runTy,
                                                                       uint32_t &capOut, std::string &dataArrTyOut) const {
  std::string p4Kind; std::vector<std::string> p4Args; int64_t p4Cap = 0; bool p4Valid = false;
  capOut = 0; std::string logElem;
  if (parseP4ContainerType(stripNullish(logTy), p4Kind, p4Args, p4Cap, p4Valid) && p4Valid && p4Kind == "SmallVec") {
    logElem = p4Args[0]; capOut = static_cast<uint32_t>(p4Cap);
  }
  std::string runElem = logElem;
  if (const HirTypeDecl *svTd = prog.findType(stripNullish(runTy))) {
    for (const auto &sf : svTd->fields) {
      if (sf.name == "data") {
        dataArrTyOut = sf.type; uint32_t rn = 0;
        if (parseFixedArrayType(sf.type, runElem, rn) && capOut == 0) capOut = rn;
        break;
      }
    }
  }
  if (dataArrTyOut.empty() && capOut > 0) dataArrTyOut = "FixedArray<" + runElem + "," + std::to_string(capOut) + ">";
  return {logElem, runElem};
}

void VcLowerer::emitWriteEnvelopeHeader(std::vector<HirStmt> &out, uint32_t fieldCount,
                                        uint64_t schemaHash, const HirSpan &sp) {
  out.push_back(mkWr("writeU32LE", mkU32(kVcMagic0, sp), sp));
  out.push_back(mkWr("writeU32LE", mkU32(kVcMagic1, sp), sp));
  out.push_back(mkWr("writeU32LE", mkU32(kVcFormatVersion, sp), sp));
  out.push_back(mkWr("writeU32LE", mkU32(fieldCount, sp), sp));
  out.push_back(mkWr("writeU64LE", mkU64(schemaHash, sp), sp));
}

void VcLowerer::emitEncodePayload(std::vector<HirStmt> &out, std::unique_ptr<HirExpr> val,
                                  const std::string &logTy, const std::string &runTy, const HirSpan &sp) {
  VcWireKind wk = classifyWireKind(logTy, runTy);
  switch (wk) {
  case VC_KIND_BOOL: {
    auto tr = std::make_unique<HirExpr>(); tr->kind = "ternary"; tr->type = "u32";
    tr->cond = std::move(val); tr->thenExpr = mkU32(1, sp); tr->elseExpr = mkU32(0, sp); tr->span = sp;
    out.push_back(mkWr("writeU8", std::move(tr), sp)); return;
  }
  case VC_KIND_U8: out.push_back(mkWr("writeU8", mkConv("u32", "wrap", std::move(val), sp), sp)); return;
  case VC_KIND_I8: out.push_back(mkWr("writeI8", mkConv("i32", "wrap", std::move(val), sp), sp)); return;
  case VC_KIND_U16: out.push_back(mkWr("writeU16LE", mkConv("u32", "wrap", std::move(val), sp), sp)); return;
  case VC_KIND_I16: out.push_back(mkWr("writeI16LE", mkConv("i32", "wrap", std::move(val), sp), sp)); return;
  case VC_KIND_F16: out.push_back(mkWr("writeU16LE", mkConv("u32", "wrap", mkConv("u16", "reinterpret", std::move(val), sp), sp), sp)); return;
  case VC_KIND_I32: case VC_KIND_FX32: out.push_back(mkWr("writeI32LE", std::move(val), sp)); return;
  case VC_KIND_U32: out.push_back(mkWr("writeU32LE", std::move(val), sp)); return;
  case VC_KIND_I64: case VC_KIND_FX64: out.push_back(mkWr("writeI64LE", std::move(val), sp)); return;
  case VC_KIND_U64: case VC_KIND_HANDLE: out.push_back(mkWr("writeU64LE", std::move(val), sp)); return;
  case VC_KIND_F32: out.push_back(mkWr("writeF32LE", std::move(val), sp)); return;
  case VC_KIND_F64: out.push_back(mkWr("writeF64LE", std::move(val), sp)); return;
  case VC_KIND_STRING: {
    std::string vS = fresh("__vc_s"), vSv = fresh("__vc_sv");
    out.push_back(mkVar(vS, "string", false, std::move(val), sp));
    auto sv = std::make_unique<HirExpr>(); sv->kind = "string_view"; sv->op = "from_string_strict";
    sv->type = "StringView"; sv->left = mkLocal(vS, "string", sp); sv->span = sp;
    out.push_back(mkVar(vSv, "StringView", false, std::move(sv), sp));
    auto ln = std::make_unique<HirExpr>(); ln->kind = "string_view"; ln->op = "byte_length";
    ln->type = "u32"; ln->receiver = mkLocal(vSv, "StringView", sp); ln->span = sp;
    out.push_back(mkWr("writeU32LE", std::move(ln), sp));
    out.push_back(mkWr("writeUtf8", mkLocal(vS, "string", sp), sp)); return;
  }
  case VC_KIND_VEC2F: case VC_KIND_VEC3F: case VC_KIND_VEC4F: case VC_KIND_QUATF: {
    std::string vt = stripNullish(logTy), vTmp = fresh("__vc_v");
    out.push_back(mkVar(vTmp, vt, false, std::move(val), sp));
    static const char *kC[4] = {"x", "y", "z", "w"};
    int cnt = (vt == "Vec2f") ? 2 : (vt == "Vec3f" ? 3 : 4);
    for (int i = 0; i < cnt; ++i) out.push_back(mkWr("writeF32LE", mkPropGet(mkLocal(vTmp, vt, sp), vt, kC[i], i, "f32", sp), sp));
    return;
  }
  case VC_KIND_MAT4F: {
    std::string vTmp = fresh("__vc_m"); out.push_back(mkVar(vTmp, "Mat4f", false, std::move(val), sp));
    static const char *kCols[4] = {"c0", "c1", "c2", "c3"}, *kC[4] = {"x", "y", "z", "w"};
    for (int c = 0; c < 4; ++c) for (int k = 0; k < 4; ++k) {
      auto col = mkPropGet(mkLocal(vTmp, "Mat4f", sp), "Mat4f", kCols[c], c, "Vec4f", sp);
      out.push_back(mkWr("writeF32LE", mkPropGet(std::move(col), "Vec4f", kC[k], k, "f32", sp), sp));
    }
    return;
  }
  case VC_KIND_VEC2FX: case VC_KIND_VEC3FX: {
    std::string vt = stripNullish(logTy), vTmp = fresh("__vc_fv");
    out.push_back(mkVar(vTmp, vt, false, std::move(val), sp));
    static const char *kC[3] = {"x", "y", "z"};
    for (int i = 0; i < (vt == "Vec3fx" ? 3 : 2); ++i) out.push_back(mkWr("writeI32LE", mkPropGet(mkLocal(vTmp, vt, sp), vt, kC[i], i, "i32", sp), sp));
    return;
  }
  case VC_KIND_FIXED_ARRAY: {
    std::string le, re, dummy; uint32_t n = 0;
    std::tie(le, re) = resolveArrayElemPair(logTy, runTy);
    if (!parseFixedArrayType(stripNullish(runTy), dummy, n)) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec invalid FixedArray '" + logTy + "'", sp); return;
    }
    out.push_back(mkWr("writeU32LE", mkU32(n, sp), sp));
    out.push_back(mkWr("writeU8", mkU32(static_cast<uint32_t>(classifyWireKind(le, re)), sp), sp));
    out.push_back(mkWr("writeU8", mkU32(0, sp), sp));
    out.push_back(mkWr("writeU16LE", mkU32(0, sp), sp));
    std::string vFa = fresh("__vc_fa"), vI = fresh("__vc_i");
    out.push_back(mkVar(vFa, stripNullish(runTy), false, std::move(val), sp));
    out.push_back(mkVar(vI, "u32", true, mkU32(0, sp), sp));
    HirStmt lp; lp.kind = "while"; lp.span = sp;
    lp.cond = mkBin("<", "bool", mkLocal(vI, "u32", sp), mkU32(n, sp), sp);
    auto eg = std::make_unique<HirExpr>(); eg->kind = "elem_get"; eg->type = re;
    eg->receiver = mkLocal(vFa, stripNullish(runTy), sp); eg->args.push_back(mkLocal(vI, "u32", sp)); eg->span = sp;
    emitEncodePayload(lp.body, std::move(eg), le, re, sp);
    lp.body.push_back(mkAssign(vI, "u32", mkBin("+", "u32", mkLocal(vI, "u32", sp), mkU32(1, sp), sp), sp));
    out.push_back(std::move(lp)); return;
  }
  case VC_KIND_SMALL_VEC: {
    uint32_t cap = 0; std::string dataArrTy, le, re;
    std::tie(le, re) = resolveSmallVecElemPair(logTy, runTy, cap, dataArrTy);
    const HirTypeDecl *svTd = prog.findType(stripNullish(runTy));
    if (!svTd || cap == 0 || dataArrTy.empty()) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec invalid SmallVec '" + logTy + "'", sp); return;
    }
    std::string vSv = fresh("__vc_sv"), vLen = fresh("__vc_svl"), vData = fresh("__vc_svd"), vI = fresh("__vc_i");
    out.push_back(mkVar(vSv, svTd->id, false, std::move(val), sp));
    out.push_back(mkVar(vLen, "u32", false, mkPropGet(mkLocal(vSv, svTd->id, sp), svTd->id, "len", 1, "u32", sp), sp));
    out.push_back(mkVar(vData, dataArrTy, false, mkPropGet(mkLocal(vSv, svTd->id, sp), svTd->id, "data", 0, dataArrTy, sp), sp));
    out.push_back(mkWr("writeU32LE", mkLocal(vLen, "u32", sp), sp));
    out.push_back(mkWr("writeU8", mkU32(static_cast<uint32_t>(classifyWireKind(le, re)), sp), sp));
    out.push_back(mkWr("writeU8", mkU32(0, sp), sp));
    out.push_back(mkWr("writeU16LE", mkU32(0, sp), sp));
    out.push_back(mkVar(vI, "u32", true, mkU32(0, sp), sp));
    HirStmt lp; lp.kind = "while"; lp.span = sp;
    lp.cond = mkBin("<", "bool", mkLocal(vI, "u32", sp), mkLocal(vLen, "u32", sp), sp);
    auto eg = std::make_unique<HirExpr>(); eg->kind = "elem_get"; eg->type = re;
    eg->receiver = mkLocal(vData, dataArrTy, sp); eg->args.push_back(mkLocal(vI, "u32", sp)); eg->span = sp;
    emitEncodePayload(lp.body, std::move(eg), le, re, sp);
    lp.body.push_back(mkAssign(vI, "u32", mkBin("+", "u32", mkLocal(vI, "u32", sp), mkU32(1, sp), sp), sp));
    out.push_back(std::move(lp)); return;
  }
  case VC_KIND_BIT_SET: {
    const HirTypeDecl *bsTd = prog.findType(stripNullish(runTy));
    std::string wordsTy; uint32_t wordCount = 0;
    if (bsTd) for (const auto &sf : bsTd->fields) {
      if (sf.name == "words") { wordsTy = sf.type; std::string d; (void)parseFixedArrayType(sf.type, d, wordCount); break; }
    }
    if (!bsTd || wordCount == 0) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec invalid BitSet '" + logTy + "'", sp); return;
    }
    std::string vBs = fresh("__vc_bs"), vW = fresh("__vc_bw"), vI = fresh("__vc_i");
    out.push_back(mkVar(vBs, bsTd->id, false, std::move(val), sp));
    out.push_back(mkVar(vW, wordsTy, false, mkPropGet(mkLocal(vBs, bsTd->id, sp), bsTd->id, "words", 0, wordsTy, sp), sp));
    out.push_back(mkWr("writeU32LE", mkU32(wordCount, sp), sp));
    out.push_back(mkVar(vI, "u32", true, mkU32(0, sp), sp));
    HirStmt lp; lp.kind = "while"; lp.span = sp;
    lp.cond = mkBin("<", "bool", mkLocal(vI, "u32", sp), mkU32(wordCount, sp), sp);
    auto eg = std::make_unique<HirExpr>(); eg->kind = "elem_get"; eg->type = "u64";
    eg->receiver = mkLocal(vW, wordsTy, sp); eg->args.push_back(mkLocal(vI, "u32", sp)); eg->span = sp;
    lp.body.push_back(mkWr("writeU64LE", std::move(eg), sp));
    lp.body.push_back(mkAssign(vI, "u32", mkBin("+", "u32", mkLocal(vI, "u32", sp), mkU32(1, sp), sp), sp));
    out.push_back(std::move(lp)); return;
  }
  case VC_KIND_STRUCT:
  case VC_KIND_TAGGED_UNION: {
    const HirTypeDecl *sub = resolveVcTargetType(prog, vtInfo, runTy);
    if (!sub) { addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec cannot resolve type '" + logTy + "'", sp); return; }
    std::vector<std::unique_ptr<HirExpr>> a;
    a.push_back(std::move(val)); a.push_back(mkLocal("w", "ByteWriter", sp));
    HirStmt cs; cs.kind = "expr"; cs.span = sp;
    cs.expr = mkCall(ensureEncodeFn(*sub, "", sp), "__vc_enc", "void", std::move(a), sp);
    out.push_back(std::move(cs)); return;
  }
  default:
    addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.encode does not support field type '" + logTy + "'", sp);
    return;
  }
}

void VcLowerer::emitEncodeStructBody(std::vector<HirStmt> &body, const HirTypeDecl &td,
                                     const std::string &ownerTypeId, llvm::StringRef skipField, const HirSpan &sp) {
  std::vector<const HirField *> fields;
  std::map<uint32_t, std::string> seenHashes;
  for (const auto &f : td.fields) {
    if (f.isStatic || (!skipField.empty() && f.name == skipField)) continue;
    uint32_t fh = fnv1a32(f.name);
    auto [it, inserted] = seenHashes.emplace(fh, f.name);
    if (!inserted) {
      addVcDiag(diags, "r03-codec-hash-collision", "VersionedCodec field hash collision between '" + it->second + "' and '" + f.name + "'", sp);
      return;
    }
    fields.push_back(&f);
  }
  std::set<std::string> visiting;
  emitWriteEnvelopeHeader(body, static_cast<uint32_t>(fields.size()), computeTypeSchemaHash(td, skipField, visiting, sp), sp);
  for (const HirField *f : fields) {
    std::string logTy = fieldLogicalType(td, *f);
    std::string vLp = fresh("__vc_lp"), vPs = fresh("__vc_ps"), vPe = fresh("__vc_pe");
    body.push_back(mkWr("writeU32LE", mkU32(fnv1a32(f->name), sp), sp));
    body.push_back(mkWr("writeU8", mkU32(static_cast<uint32_t>(classifyWireKind(logTy, f->type)), sp), sp));
    body.push_back(mkWr("writeU8", mkU32(0, sp), sp));
    body.push_back(mkWr("writeU16LE", mkU32(0, sp), sp));
    body.push_back(mkVar(vLp, "u32", false, mkByteOp("offset", "u32", mkLocal("w", "ByteWriter", sp), nullptr, sp), sp));
    body.push_back(mkWr("writeU32LE", mkU32(0, sp), sp));
    body.push_back(mkVar(vPs, "u32", false, mkByteOp("offset", "u32", mkLocal("w", "ByteWriter", sp), nullptr, sp), sp));
    emitEncodePayload(body, mkPropGet(mkLocal("v", ownerTypeId, sp), ownerTypeId, f->name, f->index, f->type, sp), logTy, f->type, sp);
    body.push_back(mkVar(vPe, "u32", false, mkByteOp("offset", "u32", mkLocal("w", "ByteWriter", sp), nullptr, sp), sp));
    body.push_back(mkWr("seek", mkLocal(vLp, "u32", sp), sp));
    body.push_back(mkWr("writeU32LE", mkBin("-", "u32", mkLocal(vPe, "u32", sp), mkLocal(vPs, "u32", sp), sp), sp));
    body.push_back(mkWr("seek", mkLocal(vPe, "u32", sp), sp));
  }
}

std::string VcLowerer::ensureEncodeFn(const HirTypeDecl &td, llvm::StringRef skipField, const HirSpan &sp) {
  std::string suffix = skipField.empty() ? "" : (":skip_" + sanitizeVcId(skipField));
  std::string fnId = "sc_vc_enc:" + sanitizeVcId(td.name) + suffix;
  if (!createdFns.insert(fnId).second) return fnId;
  HirFunction hf;
  hf.id = fnId;
  hf.name = "__vc_encode_" + sanitizeVcId(td.name) + (skipField.empty() ? "" : ("_skip_" + sanitizeVcId(skipField)));
  hf.kind = "function"; hf.returnType = "void"; hf.span = sp;
  hf.params.push_back({"v", td.id, false, false, -1, nullptr});
  hf.params.push_back({"w", "ByteWriter", false, false, -1, nullptr});
  if (td.kind == "tagged_union") {
    bool is16 = (td.discriminantBits == 16 || td.variants.size() > 256), isStrDisc = false;
    std::string discType = is16 ? "u16" : "u8";
    if (td.discriminantField != "$tag") {
      for (const auto &v : td.variants) {
        const HirTypeDecl *vtd = prog.findType(v.type);
        if (!vtd) continue;
        for (const auto &f : vtd->fields) {
          if (f.name == td.discriminantField) {
            if (f.type == "string") { isStrDisc = true; discType = "string"; }
            else if (!f.type.empty()) discType = f.type;
            break;
          }
        }
        if (isStrDisc || discType != (is16 ? "u16" : "u8")) break;
      }
    }
    std::map<uint32_t, std::string> seenVarHashes;
    for (const auto &v : td.variants) {
      auto [it, ok] = seenVarHashes.emplace(fnv1a32(v.name), v.name);
      if (!ok) {
        addVcDiag(diags, "r03-codec-hash-collision", "VersionedCodec variant hash collision between '" + it->second + "' and '" + v.name + "'", sp);
        return fnId;
      }
    }
    HirStmt sw; sw.kind = "switch"; sw.span = sp;
    sw.expr = mkPropGet(mkLocal("v", td.id, sp), td.id, td.discriminantField, 0, discType, sp);
    for (const auto &v : td.variants) {
      const HirTypeDecl *vtd = prog.findType(v.type);
      if (!vtd) continue;
      HirSwitchCase sc; sc.span = sp;
      if (td.discriminantField == "$tag" || !isStrDisc) {
        auto lit = mkI32(v.tagValue, sp);
        if (td.discriminantField == "$tag" || discType == "u8" || discType == "u16" || discType == "u32") lit->type = discType;
        sc.test = std::move(lit);
      } else sc.test = mkStr(v.name, sp);
      std::string vLp = fresh("__vc_vlp"), vPs = fresh("__vc_vps"), vPe = fresh("__vc_vpe");
      sc.body.push_back(mkWr("writeU32LE", mkU32(fnv1a32(v.name), sp), sp));
      sc.body.push_back(mkWr("writeU32LE", mkU32(static_cast<uint32_t>(v.tagValue), sp), sp));
      sc.body.push_back(mkVar(vLp, "u32", false, mkByteOp("offset", "u32", mkLocal("w", "ByteWriter", sp), nullptr, sp), sp));
      sc.body.push_back(mkWr("writeU32LE", mkU32(0, sp), sp));
      sc.body.push_back(mkVar(vPs, "u32", false, mkByteOp("offset", "u32", mkLocal("w", "ByteWriter", sp), nullptr, sp), sp));
      emitEncodeStructBody(sc.body, *vtd, td.id, td.discriminantField, sp);
      sc.body.push_back(mkVar(vPe, "u32", false, mkByteOp("offset", "u32", mkLocal("w", "ByteWriter", sp), nullptr, sp), sp));
      sc.body.push_back(mkWr("seek", mkLocal(vLp, "u32", sp), sp));
      sc.body.push_back(mkWr("writeU32LE", mkBin("-", "u32", mkLocal(vPe, "u32", sp), mkLocal(vPs, "u32", sp), sp), sp));
      sc.body.push_back(mkWr("seek", mkLocal(vPe, "u32", sp), sp));
      HirStmt brk; brk.kind = "break"; brk.span = sp; sc.body.push_back(std::move(brk));
      sw.cases.push_back(std::move(sc));
    }
    HirSwitchCase defCase; defCase.span = sp;
    defCase.body.push_back(mkTrapBounds(sp));
    sw.cases.push_back(std::move(defCase));
    hf.body.push_back(std::move(sw));
  } else {
    emitEncodeStructBody(hf.body, td, td.id, skipField, sp);
  }
  synthFns.push_back(std::move(hf));
  return fnId;
}

} // namespace tsfg::unified::vci

namespace tsfg::unified {

bool programHasVersionedCodec(const HirProgram &prog) {
  for (const auto &g : prog.globals) if (vci::exprHasVc(g.initExpr.get())) return true;
  for (const auto &fn : prog.functions) if (vci::stmtsHaveVc(fn.body)) return true;
  return false;
}

void captureVersionedCodecSnapshot(const HirProgram &prog, VersionedCodecSnapshot &outSnap) {
  outSnap.fieldLogicalTypes.clear();
  for (const auto &td : prog.types) {
    auto &fmap = outSnap.fieldLogicalTypes[td.id];
    for (const auto &f : td.fields) {
      if (!f.isStatic && !f.name.empty() && !f.type.empty()) fmap[f.name] = f.type;
    }
  }
  outSnap.captured = true;
}

bool lowerVersionedCodecCall(std::unique_ptr<HirExpr> &e,
                             HirProgram &prog,
                             const ValueTypesModuleInfo &vtInfo,
                             const VersionedCodecSnapshot *snap,
                             std::set<std::string> &createdFns,
                             std::vector<HirFunction> &synthFns,
                             uint32_t &tmpSeq,
                             std::vector<HirDiagnostic> &diags,
                             const std::string &binReadUtf8FnId,
                             int32_t &nextTypeId) {
  if (!e || e->kind != "call") return false;
  const HirSpan sp = e->span;
  vci::VcLowerer vl{prog, vtInfo, snap, createdFns, synthFns, tmpSeq, diags, binReadUtf8FnId, nextTypeId};
  if (e->target == "builtin:VersionedCodec.schemaHash") {
    if (e->typeArgs.empty()) { vci::addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.schemaHash<T>() requires explicit type argument", sp); return true; }
    const HirTypeDecl *td = vci::resolveVcTargetType(prog, vtInfo, e->typeArgs[0]);
    if (!td || (td->kind != "value" && td->kind != "component" && td->kind != "tagged_union")) {
      vci::addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.schemaHash target '" + e->typeArgs[0] + "' must be a @value/@component/tagged_union type", sp); return true;
    }
    std::set<std::string> visiting;
    e = vci::mkU64(vl.computeTypeSchemaHash(*td, "", visiting, sp), sp);
    return true;
  }
  if (e->target == "builtin:VersionedCodec.encode") {
    if (e->typeArgs.empty() || e->args.size() < 2) { vci::addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.encode<T>(val, writer) requires explicit type argument and 2 arguments", sp); return true; }
    const HirTypeDecl *td = vci::resolveVcTargetType(prog, vtInfo, e->typeArgs[0]);
    if (!td || (td->kind != "value" && td->kind != "component" && td->kind != "tagged_union")) {
      vci::addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.encode target '" + e->typeArgs[0] + "' must be a @value/@component/tagged_union type", sp); return true;
    }
    std::vector<std::unique_ptr<HirExpr>> args;
    args.push_back(std::move(e->args[0])); args.push_back(std::move(e->args[1]));
    e = vci::mkCall(vl.ensureEncodeFn(*td, "", sp), "__vc_encode", "void", std::move(args), sp);
    return true;
  }
  if (e->target == "builtin:VersionedCodec.decode") {
    if (e->typeArgs.empty() || e->args.empty()) { vci::addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.decode<T>(reader) requires explicit type argument and reader", sp); return true; }
    const HirTypeDecl *td = vci::resolveVcTargetType(prog, vtInfo, e->typeArgs[0]);
    if (!td || (td->kind != "value" && td->kind != "component" && td->kind != "tagged_union")) {
      vci::addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.decode target '" + e->typeArgs[0] + "' must be a @value/@component/tagged_union type", sp); return true;
    }
    std::vector<std::unique_ptr<HirExpr>> args;
    args.push_back(std::move(e->args[0]));
    e = vci::mkCall(vl.ensureDecodeFn(*td, "", sp), "__vc_decode", td->id, std::move(args), sp);
    return true;
  }
  return false;
}

} // namespace tsfg::unified
