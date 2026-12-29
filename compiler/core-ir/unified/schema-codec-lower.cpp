// SPDX-License-Identifier: MIT
// Wave 2 `BinaryCodec.encode/decode<T>`, `JsonCodec.decode<T>` dispatch,
// and `Uint8ArrayView` / `Int32ArrayView` / `Float32ArrayView` lowering.
#include "schema-codec-lower.h"
#include <algorithm>
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

namespace {

void addScDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
               std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = "r03-codec";
  d.phase = "semantic";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

std::string sanitizeScId(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '_') out.push_back(c);
    else out.push_back('_');
  }
  return out.empty() ? "t" : out;
}

std::string rewriteTypedViewStr(llvm::StringRef raw) {
  llvm::StringRef t = raw.trim();
  if (t == "Uint8ArrayView") return "Array<u8>";
  if (t == "Int32ArrayView") return "Array<i32>";
  if (t == "Float32ArrayView") return "Array<f32>";
  if (t.starts_with("FixedArray<") && t.ends_with(">")) {
    std::string elem;
    uint32_t n = 0;
    if (parseFixedArrayType(t, elem, n)) {
      std::string re = rewriteTypedViewStr(elem);
      if (re != elem) return "FixedArray<" + re + "," + std::to_string(n) + ">";
    }
  }
  return raw.str();
}

bool isTypedViewTypeStr(llvm::StringRef raw) {
  return raw.contains("Uint8ArrayView") || raw.contains("Int32ArrayView") ||
         raw.contains("Float32ArrayView");
}

bool isSchemaCodecCall(const HirExpr *e) {
  if (!e || e->kind != "call") return false;
  return e->target == "builtin:JsonCodec.decode" ||
         e->target == "builtin:BinaryCodec.encode" ||
         e->target == "builtin:BinaryCodec.decode" ||
         e->target == "builtin:VersionedCodec.encode" ||
         e->target == "builtin:VersionedCodec.decode" ||
         e->target == "builtin:VersionedCodec.schemaHash";
}

bool exprHasCodecOrView(const HirExpr *e) {
  if (!e) return false;
  if (isSchemaCodecCall(e) || isTypedViewTypeStr(e->type) ||
      e->type.find("DecodeResult<") != std::string::npos) return true;
  if (exprHasCodecOrView(e->left.get()) || exprHasCodecOrView(e->right.get()) ||
      exprHasCodecOrView(e->cond.get()) || exprHasCodecOrView(e->thenExpr.get()) ||
      exprHasCodecOrView(e->elseExpr.get()) || exprHasCodecOrView(e->receiver.get())) return true;
  for (const auto &a : e->args) if (exprHasCodecOrView(a.get())) return true;
  for (const auto &p : e->props) if (exprHasCodecOrView(p.value.get())) return true;
  return false;
}

bool stmtsHaveCodecOrView(const std::vector<HirStmt> &stmts);

bool stmtHasCodecOrView(const HirStmt &s) {
  if (isTypedViewTypeStr(s.type) || s.type.find("DecodeResult<") != std::string::npos) return true;
  if (exprHasCodecOrView(s.expr.get()) || exprHasCodecOrView(s.cond.get()) ||
      exprHasCodecOrView(s.update.get())) return true;
  if (s.init && stmtHasCodecOrView(*s.init)) return true;
  if (stmtsHaveCodecOrView(s.thenStmts) || stmtsHaveCodecOrView(s.elseStmts) ||
      stmtsHaveCodecOrView(s.body) || stmtsHaveCodecOrView(s.catchBody) ||
      stmtsHaveCodecOrView(s.finallyBody)) return true;
  for (const auto &c : s.cases) {
    if (exprHasCodecOrView(c.test.get()) || stmtsHaveCodecOrView(c.body)) return true;
  }
  return false;
}

bool stmtsHaveCodecOrView(const std::vector<HirStmt> &stmts) {
  for (const auto &s : stmts) {
    if (stmtHasCodecOrView(s)) return true;
  }
  return false;
}

std::unique_ptr<HirExpr> mkLocal(const std::string &n, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "local"; e->name = n; e->type = ty; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "i32"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "u32"; e->intVal = std::to_string(v); e->span = sp; return e;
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
std::unique_ptr<HirExpr> mkByteOp(const std::string &op, const std::string &retTy,
                                  std::unique_ptr<HirExpr> recv,
                                  std::unique_ptr<HirExpr> arg, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "byte_op"; e->op = op; e->type = retTy;
  e->receiver = std::move(recv); if (arg) e->args.push_back(std::move(arg)); e->span = sp; return e;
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
std::unique_ptr<HirExpr> mkStrConcat(std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "str_op"; e->op = "concat"; e->type = "string";
  e->left = std::move(l); e->right = std::move(r); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkDefaultValue(const std::string &ty, const HirProgram &prog, const HirSpan &sp) {
  if (ty == "bool" || ty == "boolean") {
    auto e = std::make_unique<HirExpr>(); e->kind = "bool_lit"; e->type = "bool"; e->boolVal = false; e->span = sp; return e;
  }
  if (ty == "f16" || ty == "f32" || ty == "f64" || ty == "number") {
    auto e = std::make_unique<HirExpr>(); e->kind = "float_lit"; e->type = ty; e->floatVal = "0.0"; e->span = sp; return e;
  }
  if (isIntScalarType(ty)) {
    auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = ty; e->intVal = "0"; e->span = sp; return e;
  }
  if (isHandleType(ty)) {
    auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = "u64"; e->intVal = "0"; e->span = sp; return e;
  }
  if (ty == "string") return mkStr("", sp);
  std::string elem; uint32_t n = 0;
  if (parseFixedArrayType(ty, elem, n)) {
    auto a = std::make_unique<HirExpr>(); a->kind = "array_lit"; a->type = ty; a->span = sp;
    for (uint32_t i = 0; i < n; ++i) a->args.push_back(mkDefaultValue(elem, prog, sp));
    return a;
  }
  if (const HirTypeDecl *td = prog.findType(ty)) {
    if (td->kind == "value" || td->kind == "component" || td->kind == "interface") {
      auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = td->id; obj->span = sp;
      for (const auto &f : td->fields) {
        if (!f.isStatic) obj->props.push_back({f.name, mkDefaultValue(f.type, prog, sp), false});
      }
      return obj;
    }
  }
  auto u = std::make_unique<HirExpr>(); u->kind = "undef"; u->type = ty; u->span = sp; return u;
}

std::unique_ptr<HirExpr> cloneSimpleExpr(const HirExpr *e) {
  if (!e) return nullptr;
  auto out = std::make_unique<HirExpr>();
  out->kind = e->kind; out->type = e->type; out->op = e->op; out->name = e->name;
  out->ownerType = e->ownerType; out->fieldIndex = e->fieldIndex; out->span = e->span;
  out->receiver = cloneSimpleExpr(e->receiver.get());
  return out;
}

struct SchemaCodecLowerer {
  HirProgram &prog;
  const ValueTypesModuleInfo &vtInfo;
  const VersionedCodecSnapshot *vcSnap;
  std::vector<HirDiagnostic> &diags;
  std::vector<HirTypeDecl> synthTypes;
  std::vector<HirFunction> synthFns;
  std::map<std::string, std::string> decodeResultTypeByTarget;
  std::set<std::string> createdFns;
  int32_t nextTypeId = 3000;
  uint32_t tmpSeq = 0;

  std::string fresh(const char *pfx) {
    return std::string(pfx) + "_" + std::to_string(tmpSeq++);
  }

  void ensureFxVecType(llvm::StringRef name) {
    if (prog.findType(name)) return;
    HirTypeDecl td;
    td.id = name.str(); td.name = name.str(); td.kind = "value";
    td.numericTypeId = ++nextTypeId;
    td.fields.push_back({"x", "i32", 0, true, false, false, nullptr});
    td.fields.push_back({"y", "i32", 1, true, false, false, nullptr});
    if (name == "Vec3fx") td.fields.push_back({"z", "i32", 2, true, false, false, nullptr});
    prog.types.push_back(std::move(td));
    prog.buildIndexes();
  }

  std::string ensureDecodeResultType(const std::string &targetId, const std::string &targetName, const HirSpan &sp) {
    auto it = decodeResultTypeByTarget.find(targetId);
    if (it != decodeResultTypeByTarget.end()) return it->second;
    std::string name = "__DecodeResult_" + sanitizeScId(targetName);
    std::string id = "sc_res:" + name;
    HirTypeDecl td;
    td.id = id; td.name = name; td.kind = "value"; td.numericTypeId = ++nextTypeId; td.span = sp;
    td.fields.push_back({"ok", "bool", 0, true, false, false, nullptr});
    td.fields.push_back({"value", targetId, 1, true, false, false, nullptr});
    td.fields.push_back({"errorOffset", "u32", 2, true, false, false, nullptr});
    td.fields.push_back({"errorPath", "string", 3, true, false, false, nullptr});
    synthTypes.push_back(std::move(td));
    decodeResultTypeByTarget[targetId] = id;
    return id;
  }

  std::string ensureBinReadUtf8Helper(const HirSpan &sp) {
    const std::string fnId = "sc_bin_read_utf8";
    if (!createdFns.insert(fnId).second) return fnId;
    std::string chFn = ensureJsonU16CharHelper(sp, createdFns, synthFns);

    HirFunction hf;
    hf.id = fnId; hf.name = "__bin_read_utf8";
    hf.kind = "function"; hf.returnType = "string"; hf.span = sp;
    hf.params.push_back({"r", "ByteReader", false, false, -1, nullptr});
    auto &b = hf.body;
    b.push_back(mkVar("n", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    b.push_back(mkVar("i", "u32", true, mkU32(0, sp), sp));
    b.push_back(mkVar("out", "string", true, mkStr("", sp), sp));

    auto appendCp = [&](std::vector<HirStmt> &st, const std::string &var) {
      std::vector<std::unique_ptr<HirExpr>> a;
      a.push_back(mkLocal(var, "i32", sp));
      st.push_back(mkAssign("out", "string",
                            mkStrConcat(mkLocal("out", "string", sp),
                                        mkCall(chFn, "__json_u16_char", "string", std::move(a), sp), sp), sp));
    };
    auto readB = [&]() {
      return mkConv("i32", "wrap", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    };

    HirStmt loop; loop.kind = "while";
    loop.cond = mkBin("<", "bool", mkLocal("i", "u32", sp), mkLocal("n", "u32", sp), sp);
    auto &lb = loop.body;
    lb.push_back(mkVar("b0", "i32", false, readB(), sp));
    lb.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(1, sp), sp), sp));

    HirStmt if1; if1.kind = "if";
    if1.cond = mkBin("<", "bool", mkLocal("b0", "i32", sp), mkI32(0x80, sp), sp);
    appendCp(if1.thenStmts, "b0");

    HirStmt if2; if2.kind = "if";
    if2.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("b0", "i32", sp), mkI32(0xC2, sp), sp),
                     mkBin("<=", "bool", mkLocal("b0", "i32", sp), mkI32(0xDF, sp), sp), sp);
    if2.thenStmts.push_back(mkVar("b1", "i32", false, readB(), sp));
    if2.thenStmts.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(1, sp), sp), sp));
    if2.thenStmts.push_back(mkVar("cp2", "i32", false,
                                  mkBin("|", "i32",
                                        mkBin("<<", "i32", mkBin("&", "i32", mkLocal("b0", "i32", sp), mkI32(0x1F, sp), sp), mkI32(6, sp), sp),
                                        mkBin("&", "i32", mkLocal("b1", "i32", sp), mkI32(0x3F, sp), sp), sp), sp));
    appendCp(if2.thenStmts, "cp2");

    HirStmt if3; if3.kind = "if";
    if3.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("b0", "i32", sp), mkI32(0xE0, sp), sp),
                     mkBin("<=", "bool", mkLocal("b0", "i32", sp), mkI32(0xEF, sp), sp), sp);
    if3.thenStmts.push_back(mkVar("c1", "i32", false, readB(), sp));
    if3.thenStmts.push_back(mkVar("c2", "i32", false, readB(), sp));
    if3.thenStmts.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(2, sp), sp), sp));
    if3.thenStmts.push_back(mkVar("cp3", "i32", false,
                                  mkBin("|", "i32",
                                        mkBin("|", "i32",
                                              mkBin("<<", "i32", mkBin("&", "i32", mkLocal("b0", "i32", sp), mkI32(0x0F, sp), sp), mkI32(12, sp), sp),
                                              mkBin("<<", "i32", mkBin("&", "i32", mkLocal("c1", "i32", sp), mkI32(0x3F, sp), sp), mkI32(6, sp), sp), sp),
                                        mkBin("&", "i32", mkLocal("c2", "i32", sp), mkI32(0x3F, sp), sp), sp), sp));
    appendCp(if3.thenStmts, "cp3");

    // 4-byte UTF-8 -> surrogate pair
    if3.elseStmts.push_back(mkVar("d1", "i32", false, readB(), sp));
    if3.elseStmts.push_back(mkVar("d2", "i32", false, readB(), sp));
    if3.elseStmts.push_back(mkVar("d3", "i32", false, readB(), sp));
    if3.elseStmts.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(3, sp), sp), sp));
    if3.elseStmts.push_back(mkVar("cp4", "i32", false,
                                  mkBin("|", "i32",
                                        mkBin("|", "i32",
                                              mkBin("<<", "i32", mkBin("&", "i32", mkLocal("b0", "i32", sp), mkI32(0x07, sp), sp), mkI32(18, sp), sp),
                                              mkBin("<<", "i32", mkBin("&", "i32", mkLocal("d1", "i32", sp), mkI32(0x3F, sp), sp), mkI32(12, sp), sp), sp),
                                        mkBin("|", "i32",
                                              mkBin("<<", "i32", mkBin("&", "i32", mkLocal("d2", "i32", sp), mkI32(0x3F, sp), sp), mkI32(6, sp), sp),
                                              mkBin("&", "i32", mkLocal("d3", "i32", sp), mkI32(0x3F, sp), sp), sp), sp), sp));
    if3.elseStmts.push_back(mkVar("off4", "i32", false, mkBin("-", "i32", mkLocal("cp4", "i32", sp), mkI32(0x10000, sp), sp), sp));
    if3.elseStmts.push_back(mkVar("hi4", "i32", false, mkBin("+", "i32", mkI32(0xD800, sp), mkBin(">>", "i32", mkLocal("off4", "i32", sp), mkI32(10, sp), sp), sp), sp));
    if3.elseStmts.push_back(mkVar("lo4", "i32", false, mkBin("+", "i32", mkI32(0xDC00, sp), mkBin("&", "i32", mkLocal("off4", "i32", sp), mkI32(0x3FF, sp), sp), sp), sp));
    appendCp(if3.elseStmts, "hi4");
    appendCp(if3.elseStmts, "lo4");

    if2.elseStmts.push_back(std::move(if3));
    if1.elseStmts.push_back(std::move(if2));
    lb.push_back(std::move(if1));
    b.push_back(std::move(loop));
    b.push_back(mkRet(mkLocal("out", "string", sp), sp));
    synthFns.push_back(std::move(hf));
    return fnId;
  }

  void emitBinEncodeField(std::vector<HirStmt> &out, std::unique_ptr<HirExpr> val,
                          const std::string &ty, const HirSpan &sp) {
    auto wr = [&](const std::string &op, std::unique_ptr<HirExpr> arg) {
      HirStmt s; s.kind = "expr"; s.span = sp;
      s.expr = mkByteOp(op, "void", mkLocal("w", "ByteWriter", sp), std::move(arg), sp);
      out.push_back(std::move(s));
    };
    std::string t = stripNullish(ty);
    if (t == "bool" || t == "boolean") {
      auto tr = std::make_unique<HirExpr>(); tr->kind = "ternary"; tr->type = "u32";
      tr->cond = std::move(val); tr->thenExpr = mkU32(1, sp); tr->elseExpr = mkU32(0, sp); tr->span = sp;
      wr("writeU8", std::move(tr));
    } else if (t == "u8") wr("writeU8", mkConv("u32", "wrap", std::move(val), sp));
    else if (t == "i8") wr("writeI8", mkConv("i32", "wrap", std::move(val), sp));
    else if (t == "u16") wr("writeU16LE", mkConv("u32", "wrap", std::move(val), sp));
    else if (t == "i16") wr("writeI16LE", mkConv("i32", "wrap", std::move(val), sp));
    else if (t == "f16") wr("writeU16LE", mkConv("u32", "wrap", mkConv("u16", "reinterpret", std::move(val), sp), sp));
    else if (t == "i32" || t == "fx32") wr("writeI32LE", std::move(val));
    else if (t == "u32") wr("writeU32LE", std::move(val));
    else if (t == "i64" || t == "isize" || t == "fx64") wr("writeI64LE", std::move(val));
    else if (t == "u64" || t == "usize" || isHandleType(t)) wr("writeU64LE", std::move(val));
    else if (t == "f32") wr("writeF32LE", std::move(val));
    else if (t == "f64" || t == "number") wr("writeF64LE", std::move(val));
    else if (t == "string") {
      std::string vS = fresh("__bstr"), vSv = fresh("__bsv");
      out.push_back(mkVar(vS, "string", false, std::move(val), sp));
      auto svExpr = std::make_unique<HirExpr>();
      svExpr->kind = "string_view"; svExpr->op = "from_string_strict"; svExpr->type = "StringView";
      svExpr->left = mkLocal(vS, "string", sp); svExpr->span = sp;
      out.push_back(mkVar(vSv, "StringView", false, std::move(svExpr), sp));
      auto lenExpr = std::make_unique<HirExpr>();
      lenExpr->kind = "string_view"; lenExpr->op = "byte_length"; lenExpr->type = "u32";
      lenExpr->receiver = mkLocal(vSv, "StringView", sp); lenExpr->span = sp;
      wr("writeU32LE", std::move(lenExpr));
      wr("writeUtf8", mkLocal(vS, "string", sp));
    } else if (t == "Vec2f" || t == "Vec3f" || t == "Vec4f" || t == "Quatf") {
      std::string vTmp = fresh("__bvec");
      out.push_back(mkVar(vTmp, t, false, std::move(val), sp));
      static const char *kComps[4] = {"x", "y", "z", "w"};
      int count = (t == "Vec2f") ? 2 : (t == "Vec3f" ? 3 : 4);
      for (int i = 0; i < count; ++i) {
        wr("writeF32LE", mkPropGet(mkLocal(vTmp, t, sp), t, kComps[i], i, "f32", sp));
      }
    } else if (t == "Mat4f") {
      std::string vTmp = fresh("__bmat");
      out.push_back(mkVar(vTmp, "Mat4f", false, std::move(val), sp));
      static const char *kCols[4] = {"c0", "c1", "c2", "c3"};
      static const char *kComps[4] = {"x", "y", "z", "w"};
      for (int c = 0; c < 4; ++c) {
        for (int k = 0; k < 4; ++k) {
          auto col = mkPropGet(mkLocal(vTmp, "Mat4f", sp), "Mat4f", kCols[c], c, "Vec4f", sp);
          wr("writeF32LE", mkPropGet(std::move(col), "Vec4f", kComps[k], k, "f32", sp));
        }
      }
    } else if (t == "Vec2fx" || t == "Vec3fx") {
      std::string vTmp = fresh("__bfxv");
      out.push_back(mkVar(vTmp, t, false, std::move(val), sp));
      static const char *kComps[3] = {"x", "y", "z"};
      int count = (t == "Vec3fx") ? 3 : 2;
      for (int i = 0; i < count; ++i) {
        wr("writeI32LE", mkPropGet(mkLocal(vTmp, t, sp), t, kComps[i], i, "i32", sp));
      }
    } else {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(t, elem, n)) {
        std::string vFa = fresh("__fa"), vBi = fresh("__bi");
        out.push_back(mkVar(vFa, t, false, std::move(val), sp));
        out.push_back(mkVar(vBi, "i32", true, mkI32(0, sp), sp));
        HirStmt l; l.kind = "while";
        l.cond = mkBin("<", "bool", mkLocal(vBi, "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
        auto eg = std::make_unique<HirExpr>(); eg->kind = "elem_get"; eg->type = elem;
        eg->receiver = mkLocal(vFa, t, sp); eg->args.push_back(mkLocal(vBi, "i32", sp)); eg->span = sp;
        emitBinEncodeField(l.body, std::move(eg), elem, sp);
        l.body.push_back(mkAssign(vBi, "i32", mkBin("+", "i32", mkLocal(vBi, "i32", sp), mkI32(1, sp), sp), sp));
        out.push_back(std::move(l));
      } else if (const HirTypeDecl *sub = prog.findType(t)) {
        if (sub->kind == "tagged_union" || sub->kind == "value" || sub->kind == "component") {
          std::string subFn = ensureBinEncodeFn(*sub, sp);
          std::vector<std::unique_ptr<HirExpr>> a;
          a.push_back(std::move(val)); a.push_back(mkLocal("w", "ByteWriter", sp));
          HirStmt cs; cs.kind = "expr"; cs.span = sp;
          cs.expr = mkCall(subFn, "__bin_enc", "void", std::move(a), sp);
          out.push_back(std::move(cs));
        } else {
          addScDiag(diags, "r03-codec-unsupported-type",
                    "BinaryCodec.encode does not support field type '" + ty + "'", sp);
        }
      } else {
        addScDiag(diags, "r03-codec-unsupported-type",
                  "BinaryCodec.encode does not support field type '" + ty + "'", sp);
      }
    }
  }

  std::unique_ptr<HirExpr> emitBinDecodeValue(std::vector<HirStmt> &out, const std::string &ty, const HirSpan &sp) {
    std::string t = stripNullish(ty);
    if (t == "bool" || t == "boolean") {
      return mkBin("!==", "bool", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkU32(0, sp), sp);
    }
    if (t == "u8") return mkConv("u8", "wrap", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (t == "i8") return mkConv("i8", "wrap", mkByteOp("readI8", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (t == "u16") return mkConv("u16", "wrap", mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (t == "i16") return mkConv("i16", "wrap", mkByteOp("readI16LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (t == "f16") return mkConv("f16", "reinterpret", mkConv("u16", "wrap", mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp), sp);
    if (t == "i32" || t == "fx32") return mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (t == "u32") return mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (t == "i64" || t == "isize" || t == "fx64") return mkByteOp("readI64LE", "i64", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (t == "u64" || t == "usize" || isHandleType(t)) return mkByteOp("readU64LE", "u64", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (t == "f32") return mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (t == "f64" || t == "number") return mkByteOp("readF64LE", "f64", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (t == "string") {
      std::string rf = ensureBinReadUtf8Helper(sp);
      std::vector<std::unique_ptr<HirExpr>> a; a.push_back(mkLocal("r", "ByteReader", sp));
      return mkCall(rf, "__bin_read_utf8", "string", std::move(a), sp);
    }
    if (t == "Vec2f") {
      std::string vx = fresh("__vx"), vy = fresh("__vy");
      out.push_back(mkVar(vx, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(vy, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      std::vector<std::unique_ptr<HirExpr>> a; a.push_back(mkLocal(vx, "f32", sp)); a.push_back(mkLocal(vy, "f32", sp));
      return mkVecOp("vec2f", "Vec2f", std::move(a), sp);
    }
    if (t == "Vec3f") {
      std::string vx = fresh("__vx"), vy = fresh("__vy"), vz = fresh("__vz");
      out.push_back(mkVar(vx, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(vy, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(vz, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      std::vector<std::unique_ptr<HirExpr>> a;
      a.push_back(mkLocal(vx, "f32", sp)); a.push_back(mkLocal(vy, "f32", sp)); a.push_back(mkLocal(vz, "f32", sp));
      return mkVecOp("vec3f", "Vec3f", std::move(a), sp);
    }
    if (t == "Vec4f") {
      std::string vx = fresh("__vx"), vy = fresh("__vy"), vz = fresh("__vz"), vw = fresh("__vw");
      out.push_back(mkVar(vx, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(vy, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(vz, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(vw, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      std::vector<std::unique_ptr<HirExpr>> a;
      a.push_back(mkLocal(vx, "f32", sp)); a.push_back(mkLocal(vy, "f32", sp));
      a.push_back(mkLocal(vz, "f32", sp)); a.push_back(mkLocal(vw, "f32", sp));
      return mkVecOp("vec4f", "Vec4f", std::move(a), sp);
    }
    if (t == "Quatf") {
      std::string qx = fresh("__qx"), qy = fresh("__qy"), qz = fresh("__qz"), qw = fresh("__qw");
      std::string qs = fresh("__qs"), qres = fresh("__qres");
      out.push_back(mkVar(qx, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(qy, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(qz, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      out.push_back(mkVar(qw, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      auto sq = mkBin("+", "f32",
                      mkBin("+", "f32", mkBin("*", "f32", mkLocal(qx, "f32", sp), mkLocal(qx, "f32", sp), sp),
                            mkBin("*", "f32", mkLocal(qy, "f32", sp), mkLocal(qy, "f32", sp), sp), sp),
                      mkBin("*", "f32", mkLocal(qz, "f32", sp), mkLocal(qz, "f32", sp), sp), sp);
      out.push_back(mkVar(qs, "f32", false,
                          mkMath1("fround", "f32", mkMath1("sqrt", "f64", mkConv("f64", "checked", std::move(sq), sp), sp), sp), sp));
      out.push_back(mkVar(qres, "Quatf", true, mkVecOp("quatfIdentity", "Quatf", {}, sp), sp));
      HirStmt ifP; ifP.kind = "if"; ifP.span = sp;
      auto z = std::make_unique<HirExpr>(); z->kind = "float_lit"; z->type = "f32"; z->floatVal = "0.0"; z->span = sp;
      ifP.cond = mkBin(">", "bool", mkLocal(qs, "f32", sp), std::move(z), sp);
      std::string qinv = fresh("__qinv"), qang = fresh("__qang");
      auto one = std::make_unique<HirExpr>(); one->kind = "float_lit"; one->type = "f32"; one->floatVal = "1.0"; one->span = sp;
      auto two = std::make_unique<HirExpr>(); two->kind = "float_lit"; two->type = "f64"; two->floatVal = "2.0"; two->span = sp;
      ifP.thenStmts.push_back(mkVar(qinv, "f32", false, mkBin("/", "f32", std::move(one), mkLocal(qs, "f32", sp), sp), sp));
      ifP.thenStmts.push_back(mkVar(qang, "f32", false,
                                    mkMath1("fround", "f32",
                                            mkBin("*", "f64", std::move(two),
                                                  mkMath2("atan2", "f64",
                                                          mkConv("f64", "checked", mkLocal(qs, "f32", sp), sp),
                                                          mkConv("f64", "checked", mkLocal(qw, "f32", sp), sp), sp), sp), sp), sp));
      std::vector<std::unique_ptr<HirExpr>> ax;
      ax.push_back(mkBin("*", "f32", mkLocal(qx, "f32", sp), mkLocal(qinv, "f32", sp), sp));
      ax.push_back(mkBin("*", "f32", mkLocal(qy, "f32", sp), mkLocal(qinv, "f32", sp), sp));
      ax.push_back(mkBin("*", "f32", mkLocal(qz, "f32", sp), mkLocal(qinv, "f32", sp), sp));
      std::vector<std::unique_ptr<HirExpr>> qa;
      qa.push_back(mkVecOp("vec3f", "Vec3f", std::move(ax), sp));
      qa.push_back(mkLocal(qang, "f32", sp));
      ifP.thenStmts.push_back(mkAssign(qres, "Quatf", mkVecOp("quatfFromAxisAngle", "Quatf", std::move(qa), sp), sp));
      out.push_back(std::move(ifP));
      return mkLocal(qres, "Quatf", sp);
    }
    if (t == "Mat4f") {
      addScDiag(diags, "r03-codec-unsupported-type",
                "BinaryCodec.decode does not support arbitrary Mat4f without a runtime 16-float Mat4f constructor", sp);
      return mkVecOp("mat4fIdentity", "Mat4f", {}, sp);
    }
    if (t == "Vec2fx" || t == "Vec3fx") {
      ensureFxVecType(t);
      auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = t; obj->span = sp;
      obj->props.push_back({"x", mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), false});
      obj->props.push_back({"y", mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), false});
      if (t == "Vec3fx") {
        obj->props.push_back({"z", mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), false});
      }
      return obj;
    }
    std::string elem; uint32_t n = 0;
    if (parseFixedArrayType(t, elem, n)) {
      std::string vFa = fresh("__fa"), vBi = fresh("__bi");
      out.push_back(mkVar(vFa, t, true, mkDefaultValue(t, prog, sp), sp));
      out.push_back(mkVar(vBi, "i32", true, mkI32(0, sp), sp));
      HirStmt l; l.kind = "while";
      l.cond = mkBin("<", "bool", mkLocal(vBi, "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
      auto elemVal = emitBinDecodeValue(l.body, elem, sp);
      auto es = std::make_unique<HirExpr>(); es->kind = "elem_set"; es->op = "="; es->type = elem;
      es->receiver = mkLocal(vFa, t, sp); es->args.push_back(mkLocal(vBi, "i32", sp));
      es->args.push_back(std::move(elemVal)); es->span = sp;
      HirStmt ess; ess.kind = "expr"; ess.expr = std::move(es); ess.span = sp;
      l.body.push_back(std::move(ess));
      l.body.push_back(mkAssign(vBi, "i32", mkBin("+", "i32", mkLocal(vBi, "i32", sp), mkI32(1, sp), sp), sp));
      out.push_back(std::move(l));
      return mkLocal(vFa, t, sp);
    }
    if (const HirTypeDecl *sub = prog.findType(t)) {
      if (sub->kind == "tagged_union" || sub->kind == "value" || sub->kind == "component") {
        std::string subFn = ensureBinDecodeFn(*sub, sp);
        std::vector<std::unique_ptr<HirExpr>> a; a.push_back(mkLocal("r", "ByteReader", sp));
        return mkCall(subFn, "__bin_dec", sub->id, std::move(a), sp);
      }
    }
    addScDiag(diags, "r03-codec-unsupported-type",
              "BinaryCodec.decode does not support field type '" + ty + "'", sp);
    return mkDefaultValue(ty, prog, sp);
  }

  std::string ensureBinEncodeFn(const HirTypeDecl &td, const HirSpan &sp) {
    std::string fnId = "sc_bin_enc:" + sanitizeScId(td.name);
    if (!createdFns.insert(fnId).second) return fnId;
    HirFunction hf;
    hf.id = fnId; hf.name = "__bin_encode_" + sanitizeScId(td.name);
    hf.kind = "function"; hf.returnType = "void"; hf.span = sp;
    hf.params.push_back({"v", td.id, false, false, -1, nullptr});
    hf.params.push_back({"w", "ByteWriter", false, false, -1, nullptr});

    if (td.kind == "tagged_union") {
      bool is16 = (td.discriminantBits == 16 || td.variants.size() > 256);
      bool isStrDisc = false;
      std::string discType = is16 ? "u16" : "u8";
      if (td.discriminantField != "$tag") {
        for (const auto &v : td.variants) {
          const HirTypeDecl *vtd = prog.findType(v.type);
          if (!vtd) continue;
          for (const auto &f : vtd->fields) {
            if (f.name == td.discriminantField) {
              if (f.type == "string") {
                isStrDisc = true;
                discType = "string";
              } else if (!f.type.empty()) {
                discType = f.type;
              }
              break;
            }
          }
          if (isStrDisc || discType != (is16 ? "u16" : "u8")) break;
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
          if (td.discriminantField == "$tag" || discType == "u8" || discType == "u16" || discType == "u32") {
            lit->type = discType;
          }
          sc.test = std::move(lit);
        } else {
          sc.test = mkStr(v.name, sp);
        }
        HirStmt tw; tw.kind = "expr"; tw.span = sp;
        tw.expr = mkByteOp(is16 ? "writeU16LE" : "writeU8", "void",
                           mkLocal("w", "ByteWriter", sp), mkU32(static_cast<uint32_t>(v.tagValue), sp), sp);
        sc.body.push_back(std::move(tw));
        for (const auto &f : vtd->fields) {
          if (f.isStatic || f.name == td.discriminantField) continue;
          emitBinEncodeField(sc.body, mkPropGet(mkLocal("v", td.id, sp), td.id, f.name, f.index, f.type, sp), f.type, sp);
        }
        HirStmt brk; brk.kind = "break"; brk.span = sp;
        sc.body.push_back(std::move(brk));
        sw.cases.push_back(std::move(sc));
      }
      hf.body.push_back(std::move(sw));
    } else {
      for (const auto &f : td.fields) {
        if (!f.isStatic) emitBinEncodeField(hf.body, mkPropGet(mkLocal("v", td.id, sp), td.id, f.name, f.index, f.type, sp), f.type, sp);
      }
    }
    synthFns.push_back(std::move(hf));
    return fnId;
  }

  std::string ensureBinDecodeFn(const HirTypeDecl &td, const HirSpan &sp) {
    std::string fnId = "sc_bin_dec:" + sanitizeScId(td.name);
    if (!createdFns.insert(fnId).second) return fnId;
    HirFunction hf;
    hf.id = fnId; hf.name = "__bin_decode_" + sanitizeScId(td.name);
    hf.kind = "function"; hf.returnType = td.id; hf.span = sp;
    hf.params.push_back({"r", "ByteReader", false, false, -1, nullptr});

    if (td.kind == "tagged_union") {
      bool is16 = (td.discriminantBits == 16 || td.variants.size() > 256);
      hf.body.push_back(mkVar("__tag", "u32", false,
                              mkByteOp(is16 ? "readU16LE" : "readU8", "u32",
                                       mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      HirStmt sw; sw.kind = "switch"; sw.span = sp;
      sw.expr = mkLocal("__tag", "u32", sp);
      for (const auto &v : td.variants) {
        const HirTypeDecl *vtd = prog.findType(v.type);
        if (!vtd) continue;
        HirSwitchCase sc; sc.test = mkU32(static_cast<uint32_t>(v.tagValue), sp); sc.span = sp;
        auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = vtd->id; obj->span = sp;
        for (const auto &f : vtd->fields) {
          if (f.isStatic) continue;
          if (f.name == td.discriminantField && td.discriminantField != "$tag") {
            obj->props.push_back({f.name, (f.type == "string") ? mkStr(v.name, sp) : mkI32(v.tagValue, sp), false});
          } else {
            obj->props.push_back({f.name, emitBinDecodeValue(sc.body, f.type, sp), false});
          }
        }
        sc.body.push_back(mkRet(std::move(obj), sp));
        sw.cases.push_back(std::move(sc));
      }
      hf.body.push_back(std::move(sw));
      auto trap = std::make_unique<HirExpr>(); trap->kind = "trap_bounds"; trap->type = "void"; trap->span = sp;
      HirStmt ts; ts.kind = "expr"; ts.expr = std::move(trap); ts.span = sp;
      hf.body.push_back(std::move(ts));
    } else {
      hf.body.push_back(mkVar("out", td.id, true, mkDefaultValue(td.id, prog, sp), sp));
      for (const auto &f : td.fields) {
        if (f.isStatic) continue;
        auto val = emitBinDecodeValue(hf.body, f.type, sp);
        hf.body.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f.name, f.index, f.type, std::move(val), sp));
      }
      hf.body.push_back(mkRet(mkLocal("out", td.id, sp), sp));
    }
    synthFns.push_back(std::move(hf));
    return fnId;
  }

  std::string rewriteDecodeResultTypeStr(llvm::StringRef raw) {
    if (raw.starts_with("DecodeResult<") && raw.ends_with(">")) {
      std::string inner = unwrapGenericArg(raw, "DecodeResult<");
      if (const HirTypeDecl *td = prog.findType(inner)) {
        return ensureDecodeResultType(td->id, td->name, td->span);
      }
    }
    return rewriteTypedViewStr(raw);
  }

  const HirTypeDecl *resolveCodecTargetType(llvm::StringRef raw) const {
    std::string s = stripNullish(raw);
    if (const HirTypeDecl *td = prog.findType(s)) return td;
    if (s.find('|') != std::string::npos) {
      std::vector<std::string> parts;
      llvm::StringRef rem(s);
      while (!rem.empty()) {
        auto [h, t] = rem.split('|');
        std::string p = h.trim().str();
        if (!p.empty()) parts.push_back(std::move(p));
        rem = t;
      }
      std::sort(parts.begin(), parts.end());
      std::string key;
      for (size_t i = 0; i < parts.size(); ++i) {
        if (i) key.push_back('|');
        key += parts[i];
      }
      auto it = vtInfo.unionByTypeKey.find(key);
      if (it != vtInfo.unionByTypeKey.end()) {
        return prog.findType(vtInfo.taggedUnions[it->second].unionId);
      }
      for (const auto &td : prog.types) {
        if (td.kind != "tagged_union" || td.variants.size() != parts.size()) continue;
        std::vector<std::string> vts;
        vts.reserve(td.variants.size());
        for (const auto &v : td.variants) vts.push_back(v.type);
        std::sort(vts.begin(), vts.end());
        if (vts == parts) return &td;
      }
    }
    return nullptr;
  }

  void rewriteExpr(std::unique_ptr<HirExpr> &e) {
    if (!e) return;
    const HirSpan sp = e->span;
    if (e->kind == "call" && e->target == "builtin:JsonCodec.decode") {
      if (e->typeArgs.empty() || e->args.empty()) {
        addScDiag(diags, "r03-codec-unsupported-type", "JsonCodec.decode<T> requires explicit type argument and input buffer", sp);
        return;
      }
      const HirTypeDecl *td = prog.findType(e->typeArgs[0]);
      if (!td || (td->kind != "value" && td->kind != "component" && td->kind != "interface")) {
        addScDiag(diags, "r03-codec-unsupported-type", "JsonCodec.decode target '" + e->typeArgs[0] + "' must be a static value/component/interface type", sp);
        return;
      }
      rewriteExpr(e->args[0]);
      bool isSv = (e->args[0] && stripNullish(e->args[0]->type) == "StringView");
      std::string resId = ensureDecodeResultType(td->id, td->name, sp);
      std::string fnId = synthesizeJsonDecoderFn(prog, *td, resId, isSv, sp, createdFns, synthTypes, synthFns, nextTypeId, diags);
      std::vector<std::unique_ptr<HirExpr>> args;
      args.push_back(std::move(e->args[0]));
      e = mkCall(fnId, "__json_decode", resId, std::move(args), sp);
      return;
    }
    if (e->kind == "call" && e->target == "builtin:BinaryCodec.encode") {
      if (e->typeArgs.empty() || e->args.size() < 2) {
        addScDiag(diags, "r03-codec-unsupported-type", "BinaryCodec.encode<T>(val, writer) requires explicit type argument and 2 arguments", sp);
        return;
      }
      const HirTypeDecl *td = resolveCodecTargetType(e->typeArgs[0]);
      if (!td || (td->kind != "value" && td->kind != "component" && td->kind != "tagged_union")) {
        addScDiag(diags, "r03-codec-unsupported-type", "BinaryCodec.encode target '" + e->typeArgs[0] + "' must be a @value/@component/tagged_union type", sp);
        return;
      }
      rewriteExpr(e->args[0]);
      rewriteExpr(e->args[1]);
      std::string fnId = ensureBinEncodeFn(*td, sp);
      std::vector<std::unique_ptr<HirExpr>> args;
      args.push_back(std::move(e->args[0]));
      args.push_back(std::move(e->args[1]));
      e = mkCall(fnId, "__bin_encode", "void", std::move(args), sp);
      return;
    }
    if (e->kind == "call" && e->target == "builtin:BinaryCodec.decode") {
      if (e->typeArgs.empty() || e->args.empty()) {
        addScDiag(diags, "r03-codec-unsupported-type", "BinaryCodec.decode<T>(reader) requires explicit type argument and reader", sp);
        return;
      }
      const HirTypeDecl *td = resolveCodecTargetType(e->typeArgs[0]);
      if (!td || (td->kind != "value" && td->kind != "component" && td->kind != "tagged_union")) {
        addScDiag(diags, "r03-codec-unsupported-type", "BinaryCodec.decode target '" + e->typeArgs[0] + "' must be a @value/@component/tagged_union type", sp);
        return;
      }
      rewriteExpr(e->args[0]);
      std::string fnId = ensureBinDecodeFn(*td, sp);
      std::vector<std::unique_ptr<HirExpr>> args;
      args.push_back(std::move(e->args[0]));
      e = mkCall(fnId, "__bin_decode", td->id, std::move(args), sp);
      return;
    }
    if (e->kind == "call" &&
        (e->target == "builtin:VersionedCodec.encode" ||
         e->target == "builtin:VersionedCodec.decode" ||
         e->target == "builtin:VersionedCodec.schemaHash")) {
      for (auto &a : e->args) rewriteExpr(a);
      std::string utf8FnId;
      if (e->target == "builtin:VersionedCodec.decode") {
        utf8FnId = ensureBinReadUtf8Helper(sp);
      }
      (void)lowerVersionedCodecCall(e, prog, vtInfo, vcSnap, createdFns, synthFns,
                                    tmpSeq, diags, utf8FnId, nextTypeId);
      return;
    }
    rewriteExpr(e->left); rewriteExpr(e->right); rewriteExpr(e->cond);
    rewriteExpr(e->thenExpr); rewriteExpr(e->elseExpr); rewriteExpr(e->receiver);
    for (auto &a : e->args) rewriteExpr(a);
    for (auto &p : e->props) rewriteExpr(p.value);
    e->type = rewriteDecodeResultTypeStr(e->type);
    e->ownerType = rewriteDecodeResultTypeStr(e->ownerType);
  }

  void rewriteStmts(std::vector<HirStmt> &stmts) {
    for (auto &s : stmts) {
      rewriteExpr(s.expr); rewriteExpr(s.cond); rewriteExpr(s.update);
      if (s.init) { std::vector<HirStmt> one; one.push_back(std::move(*s.init)); rewriteStmts(one); *s.init = std::move(one[0]); }
      rewriteStmts(s.thenStmts); rewriteStmts(s.elseStmts); rewriteStmts(s.body);
      rewriteStmts(s.catchBody); rewriteStmts(s.finallyBody);
      for (auto &c : s.cases) { rewriteExpr(c.test); rewriteStmts(c.body); }
      s.type = rewriteDecodeResultTypeStr(s.type);
      for (auto &it : s.iterTypes) it = rewriteDecodeResultTypeStr(it);
    }
  }
};

} // namespace

bool programHasSchemaCodecOrViews(const HirProgram &prog) {
  for (const auto &td : prog.types) {
    for (const auto &f : td.fields) {
      if (isTypedViewTypeStr(f.type) || f.type.find("DecodeResult<") != std::string::npos) return true;
    }
  }
  for (const auto &g : prog.globals) {
    if (isTypedViewTypeStr(g.type) || exprHasCodecOrView(g.initExpr.get())) return true;
  }
  for (const auto &fn : prog.functions) {
    if (isTypedViewTypeStr(fn.returnType) || fn.returnType.find("DecodeResult<") != std::string::npos) return true;
    for (const auto &p : fn.params) {
      if (isTypedViewTypeStr(p.type) || p.type.find("DecodeResult<") != std::string::npos) return true;
    }
    if (stmtsHaveCodecOrView(fn.body)) return true;
  }
  return false;
}

bool verifyAndLowerSchemaCodecAndViews(HirProgram &prog,
                                       const ValueTypesModuleInfo &vtInfo,
                                       std::vector<HirDiagnostic> &diags,
                                       const VersionedCodecSnapshot *vcSnap) {
  const size_t initialDiags = diags.size();
  int32_t maxTid = 2999;
  for (const auto &td : prog.types) if (td.numericTypeId > maxTid) maxTid = td.numericTypeId;

  SchemaCodecLowerer lr{prog, vtInfo, vcSnap, diags, {}, {}, {}, {}, maxTid + 1, 0};
  for (auto &fn : prog.functions) {
    lr.rewriteStmts(fn.body);
    fn.returnType = lr.rewriteDecodeResultTypeStr(fn.returnType);
    for (auto &p : fn.params) p.type = lr.rewriteDecodeResultTypeStr(p.type);
  }
  for (auto &g : prog.globals) {
    lr.rewriteExpr(g.initExpr);
    g.type = lr.rewriteDecodeResultTypeStr(g.type);
  }
  for (auto &td : prog.types) {
    for (auto &f : td.fields) f.type = lr.rewriteDecodeResultTypeStr(f.type);
    for (auto &f : td.staticFields) f.type = lr.rewriteDecodeResultTypeStr(f.type);
  }
  for (auto &nt : lr.synthTypes) prog.types.push_back(std::move(nt));
  for (auto &nf : lr.synthFns) prog.functions.push_back(std::move(nf));
  prog.buildIndexes();
  return diags.size() == initialDiags;
}

} // namespace tsfg::unified
