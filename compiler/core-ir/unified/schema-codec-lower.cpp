// SPDX-License-Identifier: MIT
// Wave 2 `BinaryCodec.encode/decode<T>`, `JsonCodec.decode<T>` dispatch,
// and `Uint8ArrayView` / `Int32ArrayView` / `Float32ArrayView` lowering.
#include "schema-codec-lower.h"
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
         e->target == "builtin:BinaryCodec.decode";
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
std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name,
                                const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>(); e->kind = "call"; e->target = target; e->name = name;
  e->op = name; e->type = retTy; e->args = std::move(args); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkDefaultValue(const std::string &ty, const HirProgram &prog, const HirSpan &sp) {
  if (ty == "bool" || ty == "boolean") {
    auto e = std::make_unique<HirExpr>(); e->kind = "bool_lit"; e->type = "bool"; e->boolVal = false; e->span = sp; return e;
  }
  if (ty == "f32" || ty == "f64" || ty == "number") {
    auto e = std::make_unique<HirExpr>(); e->kind = "float_lit"; e->type = ty; e->floatVal = "0.0"; e->span = sp; return e;
  }
  if (isIntScalarType(ty)) {
    auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = ty; e->intVal = "0"; e->span = sp; return e;
  }
  std::string elem; uint32_t n = 0;
  if (parseFixedArrayType(ty, elem, n)) {
    auto a = std::make_unique<HirExpr>(); a->kind = "array_lit"; a->type = ty; a->span = sp;
    for (uint32_t i = 0; i < n; ++i) a->args.push_back(mkDefaultValue(elem, prog, sp));
    return a;
  }
  if (const HirTypeDecl *td = prog.findType(ty)) {
    auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = td->id; obj->span = sp;
    for (const auto &f : td->fields) {
      if (!f.isStatic) obj->props.push_back({f.name, mkDefaultValue(f.type, prog, sp), false});
    }
    return obj;
  }
  auto u = std::make_unique<HirExpr>(); u->kind = "undef"; u->type = ty; u->span = sp; return u;
}

struct SchemaCodecLowerer {
  HirProgram &prog;
  const ValueTypesModuleInfo &vtInfo;
  std::vector<HirDiagnostic> &diags;
  std::vector<HirTypeDecl> synthTypes;
  std::vector<HirFunction> synthFns;
  std::map<std::string, std::string> decodeResultTypeByTarget;
  std::set<std::string> createdFns;
  int32_t nextTypeId = 3000;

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

  void emitBinEncodeField(std::vector<HirStmt> &out, std::unique_ptr<HirExpr> val,
                          const std::string &ty, const HirSpan &sp) {
    auto wr = [&](const std::string &op, std::unique_ptr<HirExpr> arg) {
      HirStmt s; s.kind = "expr"; s.span = sp;
      s.expr = mkByteOp(op, "void", mkLocal("w", "ByteWriter", sp), std::move(arg), sp);
      out.push_back(std::move(s));
    };
    if (ty == "bool" || ty == "boolean") {
      auto t = std::make_unique<HirExpr>(); t->kind = "ternary"; t->type = "u32";
      t->cond = std::move(val); t->thenExpr = mkU32(1, sp); t->elseExpr = mkU32(0, sp); t->span = sp;
      wr("writeU8", std::move(t));
    } else if (ty == "u8") wr("writeU8", mkConv("u32", "wrap", std::move(val), sp));
    else if (ty == "i8") wr("writeI8", mkConv("i32", "wrap", std::move(val), sp));
    else if (ty == "u16") wr("writeU16LE", mkConv("u32", "wrap", std::move(val), sp));
    else if (ty == "i16") wr("writeI16LE", mkConv("i32", "wrap", std::move(val), sp));
    else if (ty == "i32") wr("writeI32LE", std::move(val));
    else if (ty == "u32") wr("writeU32LE", std::move(val));
    else if (ty == "i64" || ty == "isize") wr("writeI64LE", std::move(val));
    else if (ty == "u64" || ty == "usize") wr("writeU64LE", std::move(val));
    else if (ty == "f32") wr("writeF32LE", std::move(val));
    else if (ty == "f64" || ty == "number") wr("writeF64LE", std::move(val));
    else {
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(ty, elem, n)) {
        out.push_back(mkVar("__bi", "i32", true, mkI32(0, sp), sp));
        HirStmt l; l.kind = "while";
        l.cond = mkBin("<", "bool", mkLocal("__bi", "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
        auto eg = std::make_unique<HirExpr>(); eg->kind = "elem_get"; eg->type = elem;
        eg->receiver = std::move(val); eg->args.push_back(mkLocal("__bi", "i32", sp)); eg->span = sp;
        emitBinEncodeField(l.body, std::move(eg), elem, sp);
        l.body.push_back(mkAssign("__bi", "i32", mkBin("+", "i32", mkLocal("__bi", "i32", sp), mkI32(1, sp), sp), sp));
        out.push_back(std::move(l));
      } else if (const HirTypeDecl *sub = prog.findType(ty)) {
        std::string subFn = ensureBinEncodeFn(*sub, sp);
        std::vector<std::unique_ptr<HirExpr>> a;
        a.push_back(std::move(val)); a.push_back(mkLocal("w", "ByteWriter", sp));
        HirStmt cs; cs.kind = "expr"; cs.span = sp;
        cs.expr = mkCall(subFn, "__bin_enc", "void", std::move(a), sp);
        out.push_back(std::move(cs));
      }
    }
  }

  std::unique_ptr<HirExpr> mkBinDecodeField(const std::string &ty, const HirSpan &sp) {
    if (ty == "bool" || ty == "boolean") {
      return mkBin("!==", "bool", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkU32(0, sp), sp);
    }
    if (ty == "u8") return mkConv("u8", "wrap", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (ty == "i8") return mkConv("i8", "wrap", mkByteOp("readI8", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (ty == "u16") return mkConv("u16", "wrap", mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (ty == "i16") return mkConv("i16", "wrap", mkByteOp("readI16LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    if (ty == "i32") return mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (ty == "u32") return mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (ty == "i64" || ty == "isize") return mkByteOp("readI64LE", "i64", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (ty == "u64" || ty == "usize") return mkByteOp("readU64LE", "u64", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (ty == "f32") return mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (ty == "f64" || ty == "number") return mkByteOp("readF64LE", "f64", mkLocal("r", "ByteReader", sp), nullptr, sp);
    if (const HirTypeDecl *sub = prog.findType(ty)) {
      std::string subFn = ensureBinDecodeFn(*sub, sp);
      std::vector<std::unique_ptr<HirExpr>> a; a.push_back(mkLocal("r", "ByteReader", sp));
      return mkCall(subFn, "__bin_dec", sub->id, std::move(a), sp);
    }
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
    for (const auto &f : td.fields) {
      if (!f.isStatic) emitBinEncodeField(hf.body, mkPropGet(mkLocal("v", td.id, sp), td.id, f.name, f.index, f.type, sp), f.type, sp);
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
    hf.body.push_back(mkVar("out", td.id, true, mkDefaultValue(td.id, prog, sp), sp));
    for (const auto &f : td.fields) {
      if (f.isStatic) continue;
      std::string elem; uint32_t n = 0;
      if (parseFixedArrayType(f.type, elem, n)) {
        hf.body.push_back(mkVar("__fa", f.type, true, mkDefaultValue(f.type, prog, sp), sp));
        hf.body.push_back(mkVar("__bi", "i32", true, mkI32(0, sp), sp));
        HirStmt l; l.kind = "while";
        l.cond = mkBin("<", "bool", mkLocal("__bi", "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
        auto es = std::make_unique<HirExpr>(); es->kind = "elem_set"; es->op = "="; es->type = elem;
        es->receiver = mkLocal("__fa", f.type, sp); es->args.push_back(mkLocal("__bi", "i32", sp));
        es->args.push_back(mkBinDecodeField(elem, sp)); es->span = sp;
        HirStmt ess; ess.kind = "expr"; ess.expr = std::move(es); ess.span = sp;
        l.body.push_back(std::move(ess));
        l.body.push_back(mkAssign("__bi", "i32", mkBin("+", "i32", mkLocal("__bi", "i32", sp), mkI32(1, sp), sp), sp));
        hf.body.push_back(std::move(l));
        hf.body.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f.name, f.index, f.type, mkLocal("__fa", f.type, sp), sp));
      } else {
        hf.body.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f.name, f.index, f.type, mkBinDecodeField(f.type, sp), sp));
      }
    }
    hf.body.push_back(mkRet(mkLocal("out", td.id, sp), sp));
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
      std::string fnId = synthesizeJsonDecoderFn(prog, *td, resId, isSv, sp, createdFns, synthFns);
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
      const HirTypeDecl *td = prog.findType(e->typeArgs[0]);
      if (!td || (td->kind != "value" && td->kind != "component")) {
        addScDiag(diags, "r03-codec-unsupported-type", "BinaryCodec.encode target '" + e->typeArgs[0] + "' must be a @value/@component type", sp);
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
      const HirTypeDecl *td = prog.findType(e->typeArgs[0]);
      if (!td || (td->kind != "value" && td->kind != "component")) {
        addScDiag(diags, "r03-codec-unsupported-type", "BinaryCodec.decode target '" + e->typeArgs[0] + "' must be a @value/@component type", sp);
        return;
      }
      rewriteExpr(e->args[0]);
      std::string fnId = ensureBinDecodeFn(*td, sp);
      std::vector<std::unique_ptr<HirExpr>> args;
      args.push_back(std::move(e->args[0]));
      e = mkCall(fnId, "__bin_decode", td->id, std::move(args), sp);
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
                                       std::vector<HirDiagnostic> &diags) {
  const size_t initialDiags = diags.size();
  int32_t maxTid = 2999;
  for (const auto &td : prog.types) if (td.numericTypeId > maxTid) maxTid = td.numericTypeId;

  SchemaCodecLowerer lr{prog, vtInfo, diags, {}, {}, {}, {}, maxTid + 1};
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
