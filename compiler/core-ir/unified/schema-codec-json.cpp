// SPDX-License-Identifier: MIT
// Zero-alloc FSM byte parser synthesizer for `JsonCodec.decode<T>(ReadSpan<u8> | StringView)`.
#include "schema-codec-lower.h"
#include <cstdint>

namespace tsfg::unified {

namespace {

void addJsonDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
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

std::string sanitizeJsonId(llvm::StringRef s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || c == '_') out.push_back(c);
    else out.push_back('_');
  }
  return out.empty() ? "t" : out;
}

std::unique_ptr<HirExpr> mkLocal(const std::string &n, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "local"; e->name = n; e->type = ty; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit"; e->type = "i32"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit"; e->type = "u32"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkU64(uint64_t v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "int_lit"; e->type = "u64"; e->intVal = std::to_string(v); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkF64(const std::string &v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "float_lit"; e->type = "f64"; e->floatVal = v; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkBool(bool v, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "bool_lit"; e->type = "bool"; e->boolVal = v; e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkStr(const std::string &s, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "str_lit"; e->type = "string"; e->strVal = s; e->codeUnits = utf8ToUtf16(s); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "binary"; e->op = op; e->type = ty; e->left = std::move(l); e->right = std::move(r); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkNot(std::unique_ptr<HirExpr> l, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "unary"; e->op = "!"; e->type = "bool"; e->left = std::move(l); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkConv(const std::string &dst, const std::string &k,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "convert"; e->type = dst; e->convKind = k; e->left = std::move(src); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkTern(const std::string &ty, std::unique_ptr<HirExpr> c,
                                std::unique_ptr<HirExpr> t, std::unique_ptr<HirExpr> f, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "ternary"; e->type = ty; e->cond = std::move(c); e->thenExpr = std::move(t); e->elseExpr = std::move(f); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name,
                                const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "call"; e->target = target; e->name = name; e->op = name; e->type = retTy; e->args = std::move(args); e->span = sp; return e;
}
std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                                   const std::string &n, int32_t idx, const std::string &ty, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_get"; e->ownerType = owner; e->name = n; e->fieldIndex = idx; e->type = ty; e->receiver = std::move(recv); e->span = sp; return e;
}
HirStmt mkPropSet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                  const std::string &n, int32_t idx, const std::string &ty,
                  std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "prop_set"; e->op = "="; e->ownerType = owner; e->name = n; e->fieldIndex = idx; e->type = ty;
  e->receiver = std::move(recv); e->right = std::move(val); e->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
HirStmt mkVar(const std::string &n, const std::string &ty, bool mut,
              std::unique_ptr<HirExpr> init, const HirSpan &sp) {
  HirStmt s; s.kind = "var"; s.name = n; s.type = ty; s.mutableVar = mut; s.expr = std::move(init); s.span = sp; return s;
}
HirStmt mkAssign(const std::string &n, const std::string &ty,
                 std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "assign"; e->op = "="; e->type = ty; e->left = mkLocal(n, ty, sp); e->right = std::move(val); e->span = sp;
  HirStmt s; s.kind = "expr"; s.expr = std::move(e); s.span = sp; return s;
}
HirStmt mkRet(std::unique_ptr<HirExpr> val, const HirSpan &sp) {
  HirStmt s; s.kind = "return"; s.expr = std::move(val); s.span = sp; return s;
}
HirStmt mkBrk(const HirSpan &sp) { HirStmt s; s.kind = "break"; s.span = sp; return s; }
HirStmt mkCont(const HirSpan &sp) { HirStmt s; s.kind = "continue"; s.span = sp; return s; }
std::unique_ptr<HirExpr> mkStrConcat(std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r, const HirSpan &sp) {
  auto e = std::make_unique<HirExpr>();
  e->kind = "str_op"; e->op = "concat"; e->type = "string";
  e->left = std::move(l); e->right = std::move(r); e->span = sp; return e;
}

std::unique_ptr<HirExpr> mkDefaultValue(const std::string &ty, const HirProgram &prog, const HirSpan &sp) {
  if (ty == "bool" || ty == "boolean") return mkBool(false, sp);
  if (ty == "f16" || ty == "f32" || ty == "f64" || ty == "number") {
    auto e = std::make_unique<HirExpr>(); e->kind = "float_lit"; e->type = ty; e->floatVal = "0.0"; e->span = sp; return e;
  }
  if (isIntScalarType(ty)) {
    auto e = std::make_unique<HirExpr>(); e->kind = "int_lit"; e->type = ty; e->intVal = "0"; e->span = sp; return e;
  }
  if (ty == "string") return mkStr("", sp);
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

std::unique_ptr<HirExpr> mkByteLen(const std::string &inVar, bool isSv, const HirSpan &sp) {
  if (isSv) {
    auto e = std::make_unique<HirExpr>();
    e->kind = "string_view"; e->op = "byte_length"; e->type = "u32";
    e->receiver = mkLocal(inVar, "StringView", sp); e->span = sp;
    return mkConv("i32", "wrap", std::move(e), sp);
  }
  return mkConv("i32", "wrap",
                mkPropGet(mkLocal(inVar, "ReadSpan<u8>", sp), "ReadSpan<u8>", "length", 0, "u32", sp), sp);
}

std::unique_ptr<HirExpr> mkByteAt(const std::string &inVar, bool isSv,
                                  std::unique_ptr<HirExpr> posExpr, const HirSpan &sp) {
  if (isSv) {
    auto e = std::make_unique<HirExpr>();
    e->kind = "string_view"; e->op = "byte_at"; e->type = "u8";
    e->receiver = mkLocal(inVar, "StringView", sp); e->args.push_back(std::move(posExpr)); e->span = sp;
    return mkConv("i32", "wrap", std::move(e), sp);
  }
  auto e = std::make_unique<HirExpr>();
  e->kind = "elem_get"; e->type = "u8";
  e->receiver = mkLocal(inVar, "ReadSpan<u8>", sp); e->args.push_back(std::move(posExpr)); e->span = sp;
  return mkConv("i32", "wrap", std::move(e), sp);
}

std::string ensureJsonStrResType(const HirSpan &sp,
                                 std::set<std::string> &createdFns,
                                 std::vector<HirTypeDecl> &synthTypes,
                                 int32_t &nextTypeId) {
  const std::string id = "sc_json_str_res";
  if (!createdFns.insert("type:" + id).second) return id;
  HirTypeDecl td;
  td.id = id; td.name = "__JsonStrRes"; td.kind = "value"; td.numericTypeId = ++nextTypeId; td.span = sp;
  td.fields.push_back({"ok", "bool", 0, true, false, false, nullptr});
  td.fields.push_back({"value", "string", 1, true, false, false, nullptr});
  td.fields.push_back({"nextPos", "i32", 2, true, false, false, nullptr});
  synthTypes.push_back(std::move(td));
  return id;
}

std::string ensureJsonObjResType(const HirTypeDecl &targetTd, const HirSpan &sp,
                                 std::set<std::string> &createdFns,
                                 std::vector<HirTypeDecl> &synthTypes,
                                 int32_t &nextTypeId) {
  std::string name = "__JsonObjRes_" + sanitizeJsonId(targetTd.name);
  std::string id = "sc_json_obj_res:" + name;
  if (!createdFns.insert("type:" + id).second) return id;
  HirTypeDecl td;
  td.id = id; td.name = name; td.kind = "value"; td.numericTypeId = ++nextTypeId; td.span = sp;
  td.fields.push_back({"ok", "bool", 0, true, false, false, nullptr});
  td.fields.push_back({"value", targetTd.id, 1, true, false, false, nullptr});
  td.fields.push_back({"nextPos", "i32", 2, true, false, false, nullptr});
  td.fields.push_back({"errorOffset", "u32", 3, true, false, false, nullptr});
  td.fields.push_back({"errorPath", "string", 4, true, false, false, nullptr});
  synthTypes.push_back(std::move(td));
  return id;
}

std::string ensureHex4Helper(bool isSv, const HirSpan &sp,
                             std::set<std::string> &createdFns,
                             std::vector<HirFunction> &synthFns) {
  std::string fnId = isSv ? "sc_json_hex4:sv" : "sc_json_hex4:rs";
  if (!createdFns.insert(fnId).second) return fnId;
  const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
  HirFunction hf;
  hf.id = fnId; hf.name = isSv ? "__json_hex4_sv" : "__json_hex4_rs";
  hf.kind = "function"; hf.returnType = "i32"; hf.span = sp;
  hf.params.push_back({"buf", inTy, false, false, -1, nullptr});
  hf.params.push_back({"pos", "i32", false, false, -1, nullptr});
  hf.params.push_back({"len", "i32", false, false, -1, nullptr});
  auto &b = hf.body;
  HirStmt oob; oob.kind = "if";
  oob.cond = mkBin(">", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(4, sp), sp),
                   mkLocal("len", "i32", sp), sp);
  oob.thenStmts.push_back(mkRet(mkI32(-1, sp), sp));
  b.push_back(std::move(oob));
  b.push_back(mkVar("val", "i32", true, mkI32(0, sp), sp));
  b.push_back(mkVar("k", "i32", true, mkI32(0, sp), sp));
  HirStmt loop; loop.kind = "while";
  loop.cond = mkBin("<", "bool", mkLocal("k", "i32", sp), mkI32(4, sp), sp);
  loop.body.push_back(mkVar("hb", "i32", false,
                            mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkLocal("k", "i32", sp), sp), sp), sp));
  loop.body.push_back(mkVar("d", "i32", true, mkI32(-1, sp), sp));
  HirStmt if0; if0.kind = "if";
  if0.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("hb", "i32", sp), mkI32('0', sp), sp),
                   mkBin("<=", "bool", mkLocal("hb", "i32", sp), mkI32('9', sp), sp), sp);
  if0.thenStmts.push_back(mkAssign("d", "i32", mkBin("-", "i32", mkLocal("hb", "i32", sp), mkI32('0', sp), sp), sp));
  HirStmt ifA; ifA.kind = "if";
  ifA.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("hb", "i32", sp), mkI32('A', sp), sp),
                   mkBin("<=", "bool", mkLocal("hb", "i32", sp), mkI32('F', sp), sp), sp);
  ifA.thenStmts.push_back(mkAssign("d", "i32", mkBin("+", "i32", mkBin("-", "i32", mkLocal("hb", "i32", sp), mkI32('A', sp), sp), mkI32(10, sp), sp), sp));
  HirStmt ifa; ifa.kind = "if";
  ifa.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("hb", "i32", sp), mkI32('a', sp), sp),
                   mkBin("<=", "bool", mkLocal("hb", "i32", sp), mkI32('f', sp), sp), sp);
  ifa.thenStmts.push_back(mkAssign("d", "i32", mkBin("+", "i32", mkBin("-", "i32", mkLocal("hb", "i32", sp), mkI32('a', sp), sp), mkI32(10, sp), sp), sp));
  ifa.elseStmts.push_back(mkRet(mkI32(-1, sp), sp));
  ifA.elseStmts.push_back(std::move(ifa));
  if0.elseStmts.push_back(std::move(ifA));
  loop.body.push_back(std::move(if0));
  loop.body.push_back(mkAssign("val", "i32", mkBin("|", "i32", mkBin("<<", "i32", mkLocal("val", "i32", sp), mkI32(4, sp), sp), mkLocal("d", "i32", sp), sp), sp));
  loop.body.push_back(mkAssign("k", "i32", mkBin("+", "i32", mkLocal("k", "i32", sp), mkI32(1, sp), sp), sp));
  b.push_back(std::move(loop));
  b.push_back(mkRet(mkLocal("val", "i32", sp), sp));
  synthFns.push_back(std::move(hf));
  return fnId;
}

std::string ensureParseStrHelper(bool isSv, const HirSpan &sp,
                                 std::set<std::string> &createdFns,
                                 std::vector<HirTypeDecl> &synthTypes,
                                 std::vector<HirFunction> &synthFns,
                                 int32_t &nextTypeId) {
  std::string fnId = isSv ? "sc_json_parse_str:sv" : "sc_json_parse_str:rs";
  if (!createdFns.insert(fnId).second) return fnId;

  std::string resTy = ensureJsonStrResType(sp, createdFns, synthTypes, nextTypeId);
  std::string chFn = ensureJsonU16CharHelper(sp, createdFns, synthFns);
  std::string hexFn = ensureHex4Helper(isSv, sp, createdFns, synthFns);
  const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";

  auto mkStrRes = [&](bool ok, std::unique_ptr<HirExpr> val, std::unique_ptr<HirExpr> npos) {
    auto obj = std::make_unique<HirExpr>();
    obj->kind = "object_lit"; obj->type = resTy; obj->span = sp;
    obj->props.push_back({"ok", mkBool(ok, sp), false});
    obj->props.push_back({"value", std::move(val), false});
    obj->props.push_back({"nextPos", std::move(npos), false});
    return mkRet(std::move(obj), sp);
  };
  auto appendCp = [&](std::vector<HirStmt> &out, const std::string &cpExprVar) {
    std::vector<std::unique_ptr<HirExpr>> a;
    a.push_back(mkLocal(cpExprVar, "i32", sp));
    out.push_back(mkAssign("out", "string",
                           mkStrConcat(mkLocal("out", "string", sp),
                                       mkCall(chFn, "__json_u16_char", "string", std::move(a), sp), sp), sp));
  };
  auto appendConstCp = [&](std::vector<HirStmt> &out, int32_t cp) {
    std::vector<std::unique_ptr<HirExpr>> a;
    a.push_back(mkI32(cp, sp));
    out.push_back(mkAssign("out", "string",
                           mkStrConcat(mkLocal("out", "string", sp),
                                       mkCall(chFn, "__json_u16_char", "string", std::move(a), sp), sp), sp));
  };

  HirFunction hf;
  hf.id = fnId; hf.name = isSv ? "__json_parse_str_sv" : "__json_parse_str_u8";
  hf.kind = "function"; hf.returnType = resTy; hf.span = sp;
  hf.params.push_back({"buf", inTy, false, false, -1, nullptr});
  hf.params.push_back({"startPos", "i32", false, false, -1, nullptr});
  hf.params.push_back({"len", "i32", false, false, -1, nullptr});

  auto &b = hf.body;
  b.push_back(mkVar("pos", "i32", true, mkLocal("startPos", "i32", sp), sp));
  b.push_back(mkVar("out", "string", true, mkStr("", sp), sp));
  {
    HirStmt q; q.kind = "if";
    q.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                   mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('"', sp), sp), sp);
    q.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    b.push_back(std::move(q));
  }
  b.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));

  HirStmt loop; loop.kind = "while";
  loop.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
  auto &lb = loop.body;
  lb.push_back(mkVar("b0", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));

  // Unescaped control character (< 0x20) -> RFC 8259 error
  {
    HirStmt ctrl; ctrl.kind = "if";
    ctrl.cond = mkBin("<", "bool", mkLocal("b0", "i32", sp), mkI32(32, sp), sp);
    ctrl.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    lb.push_back(std::move(ctrl));
  }
  // Closing quote
  {
    HirStmt eq; eq.kind = "if";
    eq.cond = mkBin("===", "bool", mkLocal("b0", "i32", sp), mkI32('"', sp), sp);
    eq.thenStmts.push_back(mkStrRes(true, mkLocal("out", "string", sp),
                                    mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp)));
    lb.push_back(std::move(eq));
  }
  // Escape sequence
  {
    HirStmt esc; esc.kind = "if";
    esc.cond = mkBin("===", "bool", mkLocal("b0", "i32", sp), mkI32('\\', sp), sp);
    esc.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    HirStmt eof; eof.kind = "if";
    eof.cond = mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    eof.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    esc.thenStmts.push_back(std::move(eof));
    esc.thenStmts.push_back(mkVar("ec", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
    esc.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));

    std::vector<HirStmt> *eSlot = &esc.thenStmts;
    const std::pair<int32_t, int32_t> simpleEsc[] = {
        {'"', '"'}, {'\\', '\\'}, {'/', '/'}, {'b', 8}, {'f', 12}, {'n', 10}, {'r', 13}, {'t', 9},
    };
    for (const auto &[k, v] : simpleEsc) {
      HirStmt br; br.kind = "if";
      br.cond = mkBin("===", "bool", mkLocal("ec", "i32", sp), mkI32(k, sp), sp);
      appendConstCp(br.thenStmts, v);
      eSlot->push_back(std::move(br));
      eSlot = &eSlot->back().elseStmts;
    }
    // \uXXXX (+ UTF-16 surrogate pair)
    HirStmt ifU; ifU.kind = "if";
    ifU.cond = mkBin("===", "bool", mkLocal("ec", "i32", sp), mkI32('u', sp), sp);
    {
      std::vector<std::unique_ptr<HirExpr>> ha;
      ha.push_back(mkLocal("buf", inTy, sp)); ha.push_back(mkLocal("pos", "i32", sp)); ha.push_back(mkLocal("len", "i32", sp));
      ifU.thenStmts.push_back(mkVar("hi", "i32", false, mkCall(hexFn, "__json_hex4", "i32", std::move(ha), sp), sp));
      HirStmt badH; badH.kind = "if"; badH.cond = mkBin("<", "bool", mkLocal("hi", "i32", sp), mkI32(0, sp), sp);
      badH.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
      ifU.thenStmts.push_back(std::move(badH));
      ifU.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(4, sp), sp), sp));

      // Lone low surrogate -> error
      HirStmt loneLo; loneLo.kind = "if";
      loneLo.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("hi", "i32", sp), mkI32(0xDC00, sp), sp),
                          mkBin("<=", "bool", mkLocal("hi", "i32", sp), mkI32(0xDFFF, sp), sp), sp);
      loneLo.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
      ifU.thenStmts.push_back(std::move(loneLo));

      // High surrogate must be followed by \uDC00..\uDFFF
      HirStmt isHi; isHi.kind = "if";
      isHi.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("hi", "i32", sp), mkI32(0xD800, sp), sp),
                        mkBin("<=", "bool", mkLocal("hi", "i32", sp), mkI32(0xDBFF, sp), sp), sp);
      HirStmt hasU2; hasU2.kind = "if";
      hasU2.cond = mkBin("||", "bool",
                         mkBin(">", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(6, sp), sp), mkLocal("len", "i32", sp), sp),
                         mkBin("||", "bool",
                               mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('\\', sp), sp),
                               mkBin("!==", "bool", mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp), mkI32('u', sp), sp), sp), sp);
      hasU2.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
      isHi.thenStmts.push_back(std::move(hasU2));
      isHi.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), sp));
      std::vector<std::unique_ptr<HirExpr>> ha2;
      ha2.push_back(mkLocal("buf", inTy, sp)); ha2.push_back(mkLocal("pos", "i32", sp)); ha2.push_back(mkLocal("len", "i32", sp));
      isHi.thenStmts.push_back(mkVar("lo", "i32", false, mkCall(hexFn, "__json_hex4", "i32", std::move(ha2), sp), sp));
      HirStmt badLo; badLo.kind = "if";
      badLo.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal("lo", "i32", sp), mkI32(0xDC00, sp), sp),
                         mkBin(">", "bool", mkLocal("lo", "i32", sp), mkI32(0xDFFF, sp), sp), sp);
      badLo.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
      isHi.thenStmts.push_back(std::move(badLo));
      isHi.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(4, sp), sp), sp));
      appendCp(isHi.thenStmts, "hi");
      appendCp(isHi.thenStmts, "lo");
      appendCp(isHi.elseStmts, "hi");
      ifU.thenStmts.push_back(std::move(isHi));
    }
    ifU.elseStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    eSlot->push_back(std::move(ifU));
    esc.thenStmts.push_back(mkCont(sp));
    lb.push_back(std::move(esc));
  }
  // ASCII byte (< 0x80)
  {
    HirStmt asc; asc.kind = "if";
    asc.cond = mkBin("<", "bool", mkLocal("b0", "i32", sp), mkI32(0x80, sp), sp);
    appendCp(asc.thenStmts, "b0");
    asc.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    asc.thenStmts.push_back(mkCont(sp));
    lb.push_back(std::move(asc));
  }
  // 2-byte UTF-8 (0xC2..0xDF)
  {
    HirStmt u2; u2.kind = "if";
    u2.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("b0", "i32", sp), mkI32(0xC2, sp), sp),
                    mkBin("<=", "bool", mkLocal("b0", "i32", sp), mkI32(0xDF, sp), sp), sp);
    HirStmt bnd; bnd.kind = "if";
    bnd.cond = mkBin(">=", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), mkLocal("len", "i32", sp), sp);
    bnd.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u2.thenStmts.push_back(std::move(bnd));
    u2.thenStmts.push_back(mkVar("b1", "i32", false, mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp), sp));
    HirStmt contChk; contChk.kind = "if";
    contChk.cond = mkBin("!==", "bool", mkBin("&", "i32", mkLocal("b1", "i32", sp), mkI32(0xC0, sp), sp), mkI32(0x80, sp), sp);
    contChk.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u2.thenStmts.push_back(std::move(contChk));
    u2.thenStmts.push_back(mkVar("cp2", "i32", false,
                                 mkBin("|", "i32",
                                       mkBin("<<", "i32", mkBin("&", "i32", mkLocal("b0", "i32", sp), mkI32(0x1F, sp), sp), mkI32(6, sp), sp),
                                       mkBin("&", "i32", mkLocal("b1", "i32", sp), mkI32(0x3F, sp), sp), sp), sp));
    appendCp(u2.thenStmts, "cp2");
    u2.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), sp));
    u2.thenStmts.push_back(mkCont(sp));
    lb.push_back(std::move(u2));
  }
  // 3-byte UTF-8 (0xE0..0xEF)
  {
    HirStmt u3; u3.kind = "if";
    u3.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("b0", "i32", sp), mkI32(0xE0, sp), sp),
                    mkBin("<=", "bool", mkLocal("b0", "i32", sp), mkI32(0xEF, sp), sp), sp);
    HirStmt bnd; bnd.kind = "if";
    bnd.cond = mkBin(">=", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), mkLocal("len", "i32", sp), sp);
    bnd.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u3.thenStmts.push_back(std::move(bnd));
    u3.thenStmts.push_back(mkVar("c1", "i32", false, mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp), sp));
    u3.thenStmts.push_back(mkVar("c2", "i32", false, mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), sp), sp));
    HirStmt cc; cc.kind = "if";
    cc.cond = mkBin("||", "bool",
                    mkBin("!==", "bool", mkBin("&", "i32", mkLocal("c1", "i32", sp), mkI32(0xC0, sp), sp), mkI32(0x80, sp), sp),
                    mkBin("!==", "bool", mkBin("&", "i32", mkLocal("c2", "i32", sp), mkI32(0xC0, sp), sp), mkI32(0x80, sp), sp), sp);
    cc.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u3.thenStmts.push_back(std::move(cc));
    u3.thenStmts.push_back(mkVar("cp3", "i32", false,
                                 mkBin("|", "i32",
                                       mkBin("|", "i32",
                                             mkBin("<<", "i32", mkBin("&", "i32", mkLocal("b0", "i32", sp), mkI32(0x0F, sp), sp), mkI32(12, sp), sp),
                                             mkBin("<<", "i32", mkBin("&", "i32", mkLocal("c1", "i32", sp), mkI32(0x3F, sp), sp), mkI32(6, sp), sp), sp),
                                       mkBin("&", "i32", mkLocal("c2", "i32", sp), mkI32(0x3F, sp), sp), sp), sp));
    HirStmt bad3; bad3.kind = "if";
    bad3.cond = mkBin("||", "bool",
                      mkBin("<", "bool", mkLocal("cp3", "i32", sp), mkI32(0x800, sp), sp),
                      mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("cp3", "i32", sp), mkI32(0xD800, sp), sp),
                            mkBin("<=", "bool", mkLocal("cp3", "i32", sp), mkI32(0xDFFF, sp), sp), sp), sp);
    bad3.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u3.thenStmts.push_back(std::move(bad3));
    appendCp(u3.thenStmts, "cp3");
    u3.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(3, sp), sp), sp));
    u3.thenStmts.push_back(mkCont(sp));
    lb.push_back(std::move(u3));
  }
  // 4-byte UTF-8 (0xF0..0xF4) -> surrogate pair
  {
    HirStmt u4; u4.kind = "if";
    u4.cond = mkBin("&&", "bool", mkBin(">=", "bool", mkLocal("b0", "i32", sp), mkI32(0xF0, sp), sp),
                    mkBin("<=", "bool", mkLocal("b0", "i32", sp), mkI32(0xF4, sp), sp), sp);
    HirStmt bnd; bnd.kind = "if";
    bnd.cond = mkBin(">=", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(3, sp), sp), mkLocal("len", "i32", sp), sp);
    bnd.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u4.thenStmts.push_back(std::move(bnd));
    u4.thenStmts.push_back(mkVar("d1", "i32", false, mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp), sp));
    u4.thenStmts.push_back(mkVar("d2", "i32", false, mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), sp), sp));
    u4.thenStmts.push_back(mkVar("d3", "i32", false, mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(3, sp), sp), sp), sp));
    HirStmt cc; cc.kind = "if";
    cc.cond = mkBin("||", "bool",
                    mkBin("||", "bool",
                          mkBin("!==", "bool", mkBin("&", "i32", mkLocal("d1", "i32", sp), mkI32(0xC0, sp), sp), mkI32(0x80, sp), sp),
                          mkBin("!==", "bool", mkBin("&", "i32", mkLocal("d2", "i32", sp), mkI32(0xC0, sp), sp), mkI32(0x80, sp), sp), sp),
                    mkBin("!==", "bool", mkBin("&", "i32", mkLocal("d3", "i32", sp), mkI32(0xC0, sp), sp), mkI32(0x80, sp), sp), sp);
    cc.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u4.thenStmts.push_back(std::move(cc));
    u4.thenStmts.push_back(mkVar("cp4", "i32", false,
                                 mkBin("|", "i32",
                                       mkBin("|", "i32",
                                             mkBin("<<", "i32", mkBin("&", "i32", mkLocal("b0", "i32", sp), mkI32(0x07, sp), sp), mkI32(18, sp), sp),
                                             mkBin("<<", "i32", mkBin("&", "i32", mkLocal("d1", "i32", sp), mkI32(0x3F, sp), sp), mkI32(12, sp), sp), sp),
                                       mkBin("|", "i32",
                                             mkBin("<<", "i32", mkBin("&", "i32", mkLocal("d2", "i32", sp), mkI32(0x3F, sp), sp), mkI32(6, sp), sp),
                                             mkBin("&", "i32", mkLocal("d3", "i32", sp), mkI32(0x3F, sp), sp), sp), sp), sp));
    HirStmt bad4; bad4.kind = "if";
    bad4.cond = mkBin("||", "bool",
                      mkBin("<", "bool", mkLocal("cp4", "i32", sp), mkI32(0x10000, sp), sp),
                      mkBin(">", "bool", mkLocal("cp4", "i32", sp), mkI32(0x10FFFF, sp), sp), sp);
    bad4.thenStmts.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
    u4.thenStmts.push_back(std::move(bad4));
    u4.thenStmts.push_back(mkVar("off4", "i32", false, mkBin("-", "i32", mkLocal("cp4", "i32", sp), mkI32(0x10000, sp), sp), sp));
    u4.thenStmts.push_back(mkVar("hi4", "i32", false, mkBin("+", "i32", mkI32(0xD800, sp), mkBin(">>", "i32", mkLocal("off4", "i32", sp), mkI32(10, sp), sp), sp), sp));
    u4.thenStmts.push_back(mkVar("lo4", "i32", false, mkBin("+", "i32", mkI32(0xDC00, sp), mkBin("&", "i32", mkLocal("off4", "i32", sp), mkI32(0x3FF, sp), sp), sp), sp));
    appendCp(u4.thenStmts, "hi4");
    appendCp(u4.thenStmts, "lo4");
    u4.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(4, sp), sp), sp));
    u4.thenStmts.push_back(mkCont(sp));
    lb.push_back(std::move(u4));
  }
  // Any other invalid UTF-8 lead byte
  lb.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));

  b.push_back(std::move(loop));
  b.push_back(mkStrRes(false, mkStr("", sp), mkLocal("pos", "i32", sp)));
  synthFns.push_back(std::move(hf));
  return fnId;
}

void emitSkipWs(std::vector<HirStmt> &out, bool isSv, const HirSpan &sp) {
  HirStmt ws; ws.kind = "while"; ws.span = sp;
  ws.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
  ws.body.push_back(mkVar("wc", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
  auto isWs = mkBin("||", "bool",
                    mkBin("||", "bool", mkBin("===", "bool", mkLocal("wc", "i32", sp), mkI32(32, sp), sp),
                          mkBin("===", "bool", mkLocal("wc", "i32", sp), mkI32(9, sp), sp), sp),
                    mkBin("||", "bool", mkBin("===", "bool", mkLocal("wc", "i32", sp), mkI32(10, sp), sp),
                          mkBin("===", "bool", mkLocal("wc", "i32", sp), mkI32(13, sp), sp), sp), sp);
  HirStmt chk; chk.kind = "if"; chk.cond = mkNot(std::move(isWs), sp);
  chk.thenStmts.push_back(mkBrk(sp));
  ws.body.push_back(std::move(chk));
  ws.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  out.push_back(std::move(ws));
}

struct JsonErrCfg {
  const HirProgram &prog;
  std::string resTy;
  std::string tgtId;
  bool isObjSubRes = false; // true => includes nextPos field
};

HirStmt mkErrRet(const JsonErrCfg &cfg, const std::string &path, const HirSpan &sp) {
  auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = cfg.resTy; obj->span = sp;
  obj->props.push_back({"ok", mkBool(false, sp), false});
  obj->props.push_back({"value", mkDefaultValue(cfg.tgtId, cfg.prog, sp), false});
  if (cfg.isObjSubRes) {
    obj->props.push_back({"nextPos", mkLocal("pos", "i32", sp), false});
  }
  obj->props.push_back({"errorOffset", mkConv("u32", "wrap", mkLocal("pos", "i32", sp), sp), false});
  obj->props.push_back({"errorPath", mkStr(path, sp), false});
  return mkRet(std::move(obj), sp);
}

std::string ensureSkipHelper(bool isSv, const HirSpan &sp,
                             std::set<std::string> &createdFns,
                             std::vector<HirFunction> &synthFns) {
  std::string fnId = isSv ? "sc_json_skip:sv" : "sc_json_skip:rs";
  if (!createdFns.insert(fnId).second) return fnId;
  const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
  HirFunction hf;
  hf.id = fnId; hf.name = isSv ? "__json_skip_sv" : "__json_skip_rs";
  hf.kind = "function"; hf.returnType = "i32"; hf.span = sp;
  hf.params.push_back({"buf", inTy, false, false, -1, nullptr});
  hf.params.push_back({"startPos", "i32", false, false, -1, nullptr});
  hf.params.push_back({"len", "i32", false, false, -1, nullptr});
  auto &b = hf.body;
  b.push_back(mkVar("pos", "i32", true, mkLocal("startPos", "i32", sp), sp));
  b.push_back(mkVar("depth", "i32", true, mkI32(0, sp), sp));
  b.push_back(mkVar("done", "bool", true, mkBool(false, sp), sp));
  auto retErr = [&]() { return mkRet(mkBin("-", "i32", mkI32(-1, sp), mkLocal("pos", "i32", sp), sp), sp); };

  HirStmt loop; loop.kind = "while"; loop.span = sp;
  loop.cond = mkBin("&&", "bool", mkNot(mkLocal("done", "bool", sp), sp),
                    mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), sp);
  auto &lb = loop.body;
  lb.push_back(mkVar("c", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));

  // Whitespace
  HirStmt ws; ws.kind = "if";
  ws.cond = mkBin("||", "bool",
                  mkBin("||", "bool", mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(32, sp), sp),
                        mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(9, sp), sp), sp),
                  mkBin("||", "bool", mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(10, sp), sp),
                        mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(13, sp), sp), sp), sp);
  ws.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  ws.thenStmts.push_back(mkCont(sp));
  lb.push_back(std::move(ws));

  // String (with EOF escape bounds check and unterminated string check)
  HirStmt st; st.kind = "if";
  st.cond = mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32('"', sp), sp);
  st.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  st.thenStmts.push_back(mkVar("strClosed", "bool", true, mkBool(false, sp), sp));
  HirStmt sl; sl.kind = "while";
  sl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
  sl.body.push_back(mkVar("sc", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
  HirStmt esc; esc.kind = "if"; esc.cond = mkBin("===", "bool", mkLocal("sc", "i32", sp), mkI32('\\', sp), sp);
  HirStmt escEof; escEof.kind = "if";
  escEof.cond = mkBin(">=", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), mkLocal("len", "i32", sp), sp);
  escEof.thenStmts.push_back(retErr());
  esc.thenStmts.push_back(std::move(escEof));
  esc.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), sp));
  esc.thenStmts.push_back(mkCont(sp));
  sl.body.push_back(std::move(esc));
  HirStmt q; q.kind = "if"; q.cond = mkBin("===", "bool", mkLocal("sc", "i32", sp), mkI32('"', sp), sp);
  q.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  q.thenStmts.push_back(mkAssign("strClosed", "bool", mkBool(true, sp), sp));
  q.thenStmts.push_back(mkBrk(sp));
  sl.body.push_back(std::move(q));
  sl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  st.thenStmts.push_back(std::move(sl));
  HirStmt unc; unc.kind = "if"; unc.cond = mkNot(mkLocal("strClosed", "bool", sp), sp);
  unc.thenStmts.push_back(retErr());
  st.thenStmts.push_back(std::move(unc));
  HirStmt d0s; d0s.kind = "if"; d0s.cond = mkBin("===", "bool", mkLocal("depth", "i32", sp), mkI32(0, sp), sp);
  d0s.thenStmts.push_back(mkAssign("done", "bool", mkBool(true, sp), sp));
  st.thenStmts.push_back(std::move(d0s));
  st.thenStmts.push_back(mkCont(sp));
  lb.push_back(std::move(st));

  // '{' or '['
  HirStmt op; op.kind = "if";
  op.cond = mkBin("||", "bool", mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32('{', sp), sp),
                  mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32('[', sp), sp), sp);
  op.thenStmts.push_back(mkAssign("depth", "i32", mkBin("+", "i32", mkLocal("depth", "i32", sp), mkI32(1, sp), sp), sp));
  op.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  op.thenStmts.push_back(mkCont(sp));
  lb.push_back(std::move(op));

  // '}' or ']'
  HirStmt cl; cl.kind = "if";
  cl.cond = mkBin("||", "bool", mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32('}', sp), sp),
                  mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(']', sp), sp), sp);
  HirStmt und; und.kind = "if"; und.cond = mkBin("===", "bool", mkLocal("depth", "i32", sp), mkI32(0, sp), sp);
  und.thenStmts.push_back(retErr());
  cl.thenStmts.push_back(std::move(und));
  cl.thenStmts.push_back(mkAssign("depth", "i32", mkBin("-", "i32", mkLocal("depth", "i32", sp), mkI32(1, sp), sp), sp));
  cl.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  HirStmt d0c; d0c.kind = "if"; d0c.cond = mkBin("===", "bool", mkLocal("depth", "i32", sp), mkI32(0, sp), sp);
  d0c.thenStmts.push_back(mkAssign("done", "bool", mkBool(true, sp), sp));
  cl.thenStmts.push_back(std::move(d0c));
  cl.thenStmts.push_back(mkCont(sp));
  lb.push_back(std::move(cl));

  // ',' or ':'
  HirStmt sep; sep.kind = "if";
  sep.cond = mkBin("||", "bool", mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(',', sp), sp),
                   mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32(':', sp), sp), sp);
  HirStmt d0p; d0p.kind = "if"; d0p.cond = mkBin("===", "bool", mkLocal("depth", "i32", sp), mkI32(0, sp), sp);
  d0p.thenStmts.push_back(retErr());
  sep.thenStmts.push_back(std::move(d0p));
  sep.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  sep.thenStmts.push_back(mkCont(sp));
  lb.push_back(std::move(sep));

  // Primitive token (with \t (9) and \r (13) delimiters)
  HirStmt pl; pl.kind = "while";
  pl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
  pl.body.push_back(mkVar("pc", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
  auto isDelim = mkBin("||", "bool",
                       mkBin("||", "bool",
                             mkBin("||", "bool", mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(',', sp), sp),
                                   mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32('}', sp), sp), sp),
                             mkBin("||", "bool", mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(']', sp), sp),
                                   mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(' ', sp), sp), sp), sp),
                       mkBin("||", "bool",
                             mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32('\n', sp), sp),
                             mkBin("||", "bool", mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(9, sp), sp),
                                   mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(13, sp), sp), sp), sp), sp);
  HirStmt et; et.kind = "if"; et.cond = std::move(isDelim);
  et.thenStmts.push_back(mkBrk(sp));
  pl.body.push_back(std::move(et));
  pl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  lb.push_back(std::move(pl));
  HirStmt d0t; d0t.kind = "if"; d0t.cond = mkBin("===", "bool", mkLocal("depth", "i32", sp), mkI32(0, sp), sp);
  d0t.thenStmts.push_back(mkAssign("done", "bool", mkBool(true, sp), sp));
  lb.push_back(std::move(d0t));

  b.push_back(std::move(loop));
  HirStmt fail; fail.kind = "if"; fail.cond = mkNot(mkLocal("done", "bool", sp), sp);
  fail.thenStmts.push_back(retErr());
  b.push_back(std::move(fail));
  b.push_back(mkRet(mkLocal("pos", "i32", sp), sp));
  synthFns.push_back(std::move(hf));
  return fnId;
}

struct JsonSynthCtx {
  const HirProgram &prog;
  bool isSv;
  std::set<std::string> &createdFns;
  std::vector<HirTypeDecl> &synthTypes;
  std::vector<HirFunction> &synthFns;
  int32_t &nextTypeId;
  std::vector<HirDiagnostic> &diags;
  std::set<std::string> visiting;
  uint32_t tmpSeq = 0;

  std::string fresh(const char *pfx) {
    return std::string(pfx) + "_" + std::to_string(tmpSeq++);
  }

  std::string synthesizeObjDecoderAtFn(const HirTypeDecl &td, const HirSpan &sp) {
    std::string fnId = "sc_json_obj:" + sanitizeJsonId(td.name) + (isSv ? ":sv" : ":rs");
    std::string resId = ensureJsonObjResType(td, sp, createdFns, synthTypes, nextTypeId);
    if (!createdFns.insert(fnId).second) return fnId;
    if (!visiting.insert(td.id).second) {
      addJsonDiag(diags, "r03-codec-unsupported-type",
                  "JsonCodec.decode does not support recursive type cycle through '" + td.name + "'", sp);
      return fnId;
    }

    const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
    const std::string skipFnId = ensureSkipHelper(isSv, sp, createdFns, synthFns);
    JsonErrCfg errCfg{prog, resId, td.id, /*isObjSubRes=*/true};

    HirFunction hf;
    hf.id = fnId; hf.name = "__json_obj_" + sanitizeJsonId(td.name) + (isSv ? "_sv" : "_rs");
    hf.kind = "function"; hf.returnType = resId; hf.span = sp;
    hf.params.push_back({"buf", inTy, false, false, -1, nullptr});
    hf.params.push_back({"startPos", "i32", false, false, -1, nullptr});
    hf.params.push_back({"len", "i32", false, false, -1, nullptr});

    auto &b = hf.body;
    b.push_back(mkVar("pos", "i32", true, mkLocal("startPos", "i32", sp), sp));
    b.push_back(mkVar("out", td.id, true, mkDefaultValue(td.id, prog, sp), sp));
    emitSkipWs(b, isSv, sp);

    {
      HirStmt o; o.kind = "if";
      o.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                     mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('{', sp), sp), sp);
      o.thenStmts.push_back(mkErrRet(errCfg, "$", sp));
      b.push_back(std::move(o));
    }
    b.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    emitSkipWs(b, isSv, sp);
    b.push_back(mkVar("objDone", "bool", true, mkBool(false, sp), sp));
    {
      HirStmt emp; emp.kind = "if";
      emp.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                       mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('}', sp), sp), sp);
      emp.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      emp.thenStmts.push_back(mkAssign("objDone", "bool", mkBool(true, sp), sp));
      b.push_back(std::move(emp));
    }

    HirStmt loop; loop.kind = "while"; loop.span = sp;
    loop.cond = mkNot(mkLocal("objDone", "bool", sp), sp);
    auto &lb = loop.body;
    emitSkipWs(lb, isSv, sp);
    {
      HirStmt q; q.kind = "if";
      q.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                     mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('"', sp), sp), sp);
      q.thenStmts.push_back(mkErrRet(errCfg, "$", sp));
      lb.push_back(std::move(q));
    }
    lb.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    lb.push_back(mkVar("ks", "i32", false, mkLocal("pos", "i32", sp), sp));
    {
      HirStmt kl; kl.kind = "while";
      kl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
      HirStmt kq; kq.kind = "if";
      kq.cond = mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('"', sp), sp);
      kq.thenStmts.push_back(mkBrk(sp));
      kl.body.push_back(std::move(kq));
      kl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      lb.push_back(std::move(kl));
    }
    {
      HirStmt km; km.kind = "if";
      km.cond = mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
      km.thenStmts.push_back(mkErrRet(errCfg, "$", sp));
      lb.push_back(std::move(km));
    }
    lb.push_back(mkVar("kl", "i32", false, mkBin("-", "i32", mkLocal("pos", "i32", sp), mkLocal("ks", "i32", sp), sp), sp));
    lb.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    emitSkipWs(lb, isSv, sp);
    {
      HirStmt col; col.kind = "if";
      col.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                       mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(':', sp), sp), sp);
      col.thenStmts.push_back(mkErrRet(errCfg, "$", sp));
      lb.push_back(std::move(col));
    }
    lb.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    emitSkipWs(lb, isSv, sp);

    std::vector<HirStmt> *elseSlot = &lb;
    for (const auto &f : td.fields) {
      if (f.isStatic) continue;
      auto match = mkBin("===", "bool", mkLocal("kl", "i32", sp), mkI32(static_cast<int32_t>(f.name.size()), sp), sp);
      for (size_t ci = 0; ci < f.name.size(); ++ci) {
        auto bc = mkBin("===", "bool",
                        mkByteAt("buf", isSv, mkBin("+", "i32", mkLocal("ks", "i32", sp), mkI32(static_cast<int32_t>(ci), sp), sp), sp),
                        mkI32(static_cast<uint8_t>(f.name[ci]), sp), sp);
        match = mkBin("&&", "bool", std::move(match), std::move(bc), sp);
      }
      HirStmt br; br.kind = "if"; br.cond = std::move(match); br.span = sp;
      std::string tv = fresh(("__fv_" + sanitizeJsonId(f.name)).c_str());
      br.thenStmts.push_back(mkVar(tv, f.type, true, mkDefaultValue(f.type, prog, sp), sp));
      emitParseValueInto(br.thenStmts, f.type, tv, errCfg, "$." + f.name, sp);
      br.thenStmts.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f.name, f.index, f.type, mkLocal(tv, f.type, sp), sp));
      elseSlot->push_back(std::move(br));
      elseSlot = &elseSlot->back().elseStmts;
    }
    {
      auto call = mkCall(skipFnId, "__json_skip", "i32", {}, sp);
      call->args.push_back(mkLocal("buf", inTy, sp));
      call->args.push_back(mkLocal("pos", "i32", sp));
      call->args.push_back(mkLocal("len", "i32", sp));
      elseSlot->push_back(mkVar("np", "i32", false, std::move(call), sp));
      HirStmt bs; bs.kind = "if"; bs.cond = mkBin("<", "bool", mkLocal("np", "i32", sp), mkI32(0, sp), sp);
      bs.thenStmts.push_back(mkAssign("pos", "i32", mkBin("-", "i32", mkI32(-1, sp), mkLocal("np", "i32", sp), sp), sp));
      bs.thenStmts.push_back(mkErrRet(errCfg, "$", sp));
      elseSlot->push_back(std::move(bs));
      elseSlot->push_back(mkAssign("pos", "i32", mkLocal("np", "i32", sp), sp));
    }
    emitSkipWs(lb, isSv, sp);
    {
      HirStmt sep; sep.kind = "if";
      sep.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                       mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(',', sp), sp), sp);
      sep.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      HirStmt endO; endO.kind = "if";
      endO.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                        mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('}', sp), sp), sp);
      endO.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      endO.thenStmts.push_back(mkAssign("objDone", "bool", mkBool(true, sp), sp));
      endO.elseStmts.push_back(mkErrRet(errCfg, "$", sp));
      sep.elseStmts.push_back(std::move(endO));
      lb.push_back(std::move(sep));
    }
    b.push_back(std::move(loop));
    auto okObj = std::make_unique<HirExpr>(); okObj->kind = "object_lit"; okObj->type = resId; okObj->span = sp;
    okObj->props.push_back({"ok", mkBool(true, sp), false});
    okObj->props.push_back({"value", mkLocal("out", td.id, sp), false});
    okObj->props.push_back({"nextPos", mkLocal("pos", "i32", sp), false});
    okObj->props.push_back({"errorOffset", mkU32(0, sp), false});
    okObj->props.push_back({"errorPath", mkStr("", sp), false});
    b.push_back(mkRet(std::move(okObj), sp));

    visiting.erase(td.id);
    synthFns.push_back(std::move(hf));
    return fnId;
  }

  void emitParseValueInto(std::vector<HirStmt> &out, const std::string &ft,
                          const std::string &dst, const JsonErrCfg &errCfg,
                          const std::string &path, const HirSpan &sp) {
    auto byteEq = [&](int off, int32_t code) {
      return mkBin("===", "bool",
                   mkByteAt("buf", isSv, off ? mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(off, sp), sp)
                                             : mkLocal("pos", "i32", sp), sp),
                   mkI32(code, sp), sp);
    };
    if (ft == "bool" || ft == "boolean") {
      HirStmt ifT; ifT.kind = "if";
      ifT.cond = mkBin("&&", "bool", mkBin("<=", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(4, sp), sp), mkLocal("len", "i32", sp), sp),
                       mkBin("&&", "bool", mkBin("&&", "bool", byteEq(0, 't'), byteEq(1, 'r'), sp),
                             mkBin("&&", "bool", byteEq(2, 'u'), byteEq(3, 'e'), sp), sp), sp);
      ifT.thenStmts.push_back(mkAssign(dst, "bool", mkBool(true, sp), sp));
      ifT.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(4, sp), sp), sp));
      HirStmt ifF; ifF.kind = "if";
      ifF.cond = mkBin("&&", "bool", mkBin("<=", "bool", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(5, sp), sp), mkLocal("len", "i32", sp), sp),
                       mkBin("&&", "bool", mkBin("&&", "bool", byteEq(0, 'f'), mkBin("&&", "bool", byteEq(1, 'a'), byteEq(2, 'l'), sp), sp),
                             mkBin("&&", "bool", byteEq(3, 's'), byteEq(4, 'e'), sp), sp), sp);
      ifF.thenStmts.push_back(mkAssign(dst, "bool", mkBool(false, sp), sp));
      ifF.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(5, sp), sp), sp));
      ifF.elseStmts.push_back(mkErrRet(errCfg, path, sp));
      ifT.elseStmts.push_back(std::move(ifF));
      out.push_back(std::move(ifT));
      return;
    }
    if (isIntScalarType(ft)) {
      bool isS = isSignedIntType(ft);
      int bits = intScalarBits(ft);
      uint64_t pMax = bits == 8 ? (isS ? 127ULL : 255ULL) : bits == 16 ? (isS ? 32767ULL : 65535ULL)
                    : bits == 32 ? (isS ? 2147483647ULL : 4294967295ULL)
                    : (isS ? 9223372036854775807ULL : 18446744073709551615ULL);
      std::string vNeg = fresh("__neg"), vDig = fresh("__dig"), vAcc = fresh("__acc"), vMax = fresh("__max"), vDb = fresh("__db"), vDv = fresh("__dv");
      out.push_back(mkVar(vNeg, "bool", true, mkBool(false, sp), sp));
      HirStmt sgn; sgn.kind = "if";
      sgn.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '-'), sp);
      if (!isS) sgn.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      else {
        sgn.thenStmts.push_back(mkAssign(vNeg, "bool", mkBool(true, sp), sp));
        sgn.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      }
      out.push_back(std::move(sgn));
      out.push_back(mkVar(vDig, "i32", true, mkI32(0, sp), sp));
      out.push_back(mkVar(vAcc, "u64", true, mkU64(0, sp), sp));
      out.push_back(mkVar(vMax, "u64", false,
                          isS ? mkTern("u64", mkLocal(vNeg, "bool", sp), mkU64(pMax + 1ULL, sp), mkU64(pMax, sp), sp) : mkU64(pMax, sp), sp));
      HirStmt dl; dl.kind = "while";
      dl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
      dl.body.push_back(mkVar(vDb, "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
      HirStmt nd; nd.kind = "if";
      nd.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal(vDb, "i32", sp), mkI32('0', sp), sp),
                      mkBin(">", "bool", mkLocal(vDb, "i32", sp), mkI32('9', sp), sp), sp);
      nd.thenStmts.push_back(mkBrk(sp));
      dl.body.push_back(std::move(nd));
      dl.body.push_back(mkVar(vDv, "u64", false, mkConv("u64", "wrap", mkBin("-", "i32", mkLocal(vDb, "i32", sp), mkI32('0', sp), sp), sp), sp));
      HirStmt ov; ov.kind = "if";
      ov.cond = mkBin(">", "bool", mkLocal(vAcc, "u64", sp),
                      mkBin("/", "u64", mkBin("-", "u64", mkLocal(vMax, "u64", sp), mkLocal(vDv, "u64", sp), sp), mkU64(10, sp), sp), sp);
      ov.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      dl.body.push_back(std::move(ov));
      dl.body.push_back(mkAssign(vAcc, "u64", mkBin("+", "u64", mkBin("*", "u64", mkLocal(vAcc, "u64", sp), mkU64(10, sp), sp), mkLocal(vDv, "u64", sp), sp), sp));
      dl.body.push_back(mkAssign(vDig, "i32", mkBin("+", "i32", mkLocal(vDig, "i32", sp), mkI32(1, sp), sp), sp));
      dl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      out.push_back(std::move(dl));
      HirStmt noD; noD.kind = "if"; noD.cond = mkBin("===", "bool", mkLocal(vDig, "i32", sp), mkI32(0, sp), sp);
      noD.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      out.push_back(std::move(noD));
      HirStmt bf; bf.kind = "if";
      bf.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("||", "bool", byteEq(0, '.'), mkBin("||", "bool", byteEq(0, 'e'), byteEq(0, 'E'), sp), sp), sp);
      bf.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      out.push_back(std::move(bf));
      if (isS) {
        auto sv = mkTern("i64", mkLocal(vNeg, "bool", sp),
                         mkBin("-", "i64", mkConv("i64", "wrap", mkU64(0, sp), sp), mkConv("i64", "wrap", mkLocal(vAcc, "u64", sp), sp), sp),
                         mkConv("i64", "wrap", mkLocal(vAcc, "u64", sp), sp), sp);
        out.push_back(mkAssign(dst, ft, ft == "i64" ? std::move(sv) : mkConv(ft, "wrap", std::move(sv), sp), sp));
      } else {
        out.push_back(mkAssign(dst, ft, ft == "u64" ? mkLocal(vAcc, "u64", sp) : mkConv(ft, "wrap", mkLocal(vAcc, "u64", sp), sp), sp));
      }
      return;
    }
    if (isFloatScalarType(ft)) {
      std::string vNeg = fresh("__fneg"), vVal = fresh("__fval"), vDig = fresh("__fdig"), vFb = fresh("__fb");
      std::string vScale = fresh("__fscale"), vFrDig = fresh("__frdig"), vFrb = fresh("__frb");
      std::string vEneg = fresh("__eneg"), vEacc = fresh("__eacc"), vEdig = fresh("__edig"), vEb = fresh("__eb");
      std::string vFac = fresh("__efac"), vBase = fresh("__ebase"), vPe = fresh("__epe");
      out.push_back(mkVar(vNeg, "bool", true, mkBool(false, sp), sp));
      HirStmt sgn; sgn.kind = "if";
      sgn.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '-'), sp);
      sgn.thenStmts.push_back(mkAssign(vNeg, "bool", mkBool(true, sp), sp));
      sgn.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      out.push_back(std::move(sgn));
      out.push_back(mkVar(vVal, "f64", true, mkF64("0.0", sp), sp));
      out.push_back(mkVar(vDig, "i32", true, mkI32(0, sp), sp));
      HirStmt il; il.kind = "while";
      il.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
      il.body.push_back(mkVar(vFb, "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
      HirStmt nd; nd.kind = "if";
      nd.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal(vFb, "i32", sp), mkI32('0', sp), sp),
                      mkBin(">", "bool", mkLocal(vFb, "i32", sp), mkI32('9', sp), sp), sp);
      nd.thenStmts.push_back(mkBrk(sp));
      il.body.push_back(std::move(nd));
      il.body.push_back(mkAssign(vVal, "f64", mkBin("+", "f64", mkBin("*", "f64", mkLocal(vVal, "f64", sp), mkF64("10.0", sp), sp),
                                                     mkConv("f64", "checked", mkBin("-", "i32", mkLocal(vFb, "i32", sp), mkI32('0', sp), sp), sp), sp), sp));
      il.body.push_back(mkAssign(vDig, "i32", mkBin("+", "i32", mkLocal(vDig, "i32", sp), mkI32(1, sp), sp), sp));
      il.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      out.push_back(std::move(il));
      HirStmt noD; noD.kind = "if"; noD.cond = mkBin("===", "bool", mkLocal(vDig, "i32", sp), mkI32(0, sp), sp);
      noD.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      out.push_back(std::move(noD));
      // Fractional part
      HirStmt dot; dot.kind = "if";
      dot.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '.'), sp);
      dot.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      dot.thenStmts.push_back(mkVar(vScale, "f64", true, mkF64("0.1", sp), sp));
      dot.thenStmts.push_back(mkVar(vFrDig, "i32", true, mkI32(0, sp), sp));
      HirStmt fl; fl.kind = "while"; fl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
      fl.body.push_back(mkVar(vFrb, "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
      HirStmt fnd; fnd.kind = "if";
      fnd.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal(vFrb, "i32", sp), mkI32('0', sp), sp),
                       mkBin(">", "bool", mkLocal(vFrb, "i32", sp), mkI32('9', sp), sp), sp);
      fnd.thenStmts.push_back(mkBrk(sp));
      fl.body.push_back(std::move(fnd));
      fl.body.push_back(mkAssign(vVal, "f64", mkBin("+", "f64", mkLocal(vVal, "f64", sp),
                                                     mkBin("*", "f64", mkConv("f64", "checked", mkBin("-", "i32", mkLocal(vFrb, "i32", sp), mkI32('0', sp), sp), sp),
                                                           mkLocal(vScale, "f64", sp), sp), sp), sp));
      fl.body.push_back(mkAssign(vScale, "f64", mkBin("*", "f64", mkLocal(vScale, "f64", sp), mkF64("0.1", sp), sp), sp));
      fl.body.push_back(mkAssign(vFrDig, "i32", mkBin("+", "i32", mkLocal(vFrDig, "i32", sp), mkI32(1, sp), sp), sp));
      fl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      dot.thenStmts.push_back(std::move(fl));
      HirStmt nfr; nfr.kind = "if"; nfr.cond = mkBin("===", "bool", mkLocal(vFrDig, "i32", sp), mkI32(0, sp), sp);
      nfr.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      dot.thenStmts.push_back(std::move(nfr));
      out.push_back(std::move(dot));
      // Scientific notation [eE][+-]?[0-9]+
      HirStmt expIf; expIf.kind = "if";
      expIf.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                         mkBin("||", "bool", byteEq(0, 'e'), byteEq(0, 'E'), sp), sp);
      auto &eb = expIf.thenStmts;
      eb.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      eb.push_back(mkVar(vEneg, "bool", true, mkBool(false, sp), sp));
      HirStmt esgn; esgn.kind = "if";
      esgn.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '-'), sp);
      esgn.thenStmts.push_back(mkAssign(vEneg, "bool", mkBool(true, sp), sp));
      esgn.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      HirStmt epos; epos.kind = "if";
      epos.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '+'), sp);
      epos.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      esgn.elseStmts.push_back(std::move(epos));
      eb.push_back(std::move(esgn));
      eb.push_back(mkVar(vEacc, "i32", true, mkI32(0, sp), sp));
      eb.push_back(mkVar(vEdig, "i32", true, mkI32(0, sp), sp));
      HirStmt el; el.kind = "while"; el.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
      el.body.push_back(mkVar(vEb, "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
      HirStmt endE; endE.kind = "if";
      endE.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal(vEb, "i32", sp), mkI32('0', sp), sp),
                        mkBin(">", "bool", mkLocal(vEb, "i32", sp), mkI32('9', sp), sp), sp);
      endE.thenStmts.push_back(mkBrk(sp));
      el.body.push_back(std::move(endE));
      HirStmt capE; capE.kind = "if";
      capE.cond = mkBin("<", "bool", mkLocal(vEacc, "i32", sp), mkI32(400, sp), sp);
      capE.thenStmts.push_back(mkAssign(vEacc, "i32",
                                        mkBin("+", "i32", mkBin("*", "i32", mkLocal(vEacc, "i32", sp), mkI32(10, sp), sp),
                                              mkBin("-", "i32", mkLocal(vEb, "i32", sp), mkI32('0', sp), sp), sp), sp));
      el.body.push_back(std::move(capE));
      el.body.push_back(mkAssign(vEdig, "i32", mkBin("+", "i32", mkLocal(vEdig, "i32", sp), mkI32(1, sp), sp), sp));
      el.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      eb.push_back(std::move(el));
      HirStmt noEd; noEd.kind = "if"; noEd.cond = mkBin("===", "bool", mkLocal(vEdig, "i32", sp), mkI32(0, sp), sp);
      noEd.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      eb.push_back(std::move(noEd));
      // Apply 10^e cleanly via binary exponentiation (splitting large negative exponents to preserve subnormals).
      eb.push_back(mkVar(vPe, "i32", true, mkLocal(vEacc, "i32", sp), sp));
      HirStmt bigExp; bigExp.kind = "if";
      bigExp.cond = mkBin(">", "bool", mkLocal(vPe, "i32", sp), mkI32(300, sp), sp);
      bigExp.thenStmts.push_back(mkAssign(vVal, "f64",
                                          mkTern("f64", mkLocal(vEneg, "bool", sp),
                                                 mkBin("/", "f64", mkLocal(vVal, "f64", sp), mkF64("1e300", sp), sp),
                                                 mkBin("*", "f64", mkLocal(vVal, "f64", sp), mkF64("1e300", sp), sp), sp), sp));
      bigExp.thenStmts.push_back(mkAssign(vPe, "i32", mkBin("-", "i32", mkLocal(vPe, "i32", sp), mkI32(300, sp), sp), sp));
      eb.push_back(std::move(bigExp));
      eb.push_back(mkVar(vFac, "f64", true, mkF64("1.0", sp), sp));
      eb.push_back(mkVar(vBase, "f64", true, mkF64("10.0", sp), sp));
      HirStmt pwl; pwl.kind = "while";
      pwl.cond = mkBin(">", "bool", mkLocal(vPe, "i32", sp), mkI32(0, sp), sp);
      HirStmt oddB; oddB.kind = "if";
      oddB.cond = mkBin("!==", "bool", mkBin("&", "i32", mkLocal(vPe, "i32", sp), mkI32(1, sp), sp), mkI32(0, sp), sp);
      oddB.thenStmts.push_back(mkAssign(vFac, "f64", mkBin("*", "f64", mkLocal(vFac, "f64", sp), mkLocal(vBase, "f64", sp), sp), sp));
      pwl.body.push_back(std::move(oddB));
      pwl.body.push_back(mkAssign(vBase, "f64", mkBin("*", "f64", mkLocal(vBase, "f64", sp), mkLocal(vBase, "f64", sp), sp), sp));
      pwl.body.push_back(mkAssign(vPe, "i32", mkBin(">>", "i32", mkLocal(vPe, "i32", sp), mkI32(1, sp), sp), sp));
      eb.push_back(std::move(pwl));
      eb.push_back(mkAssign(vVal, "f64",
                            mkTern("f64", mkLocal(vEneg, "bool", sp),
                                   mkBin("/", "f64", mkLocal(vVal, "f64", sp), mkLocal(vFac, "f64", sp), sp),
                                   mkBin("*", "f64", mkLocal(vVal, "f64", sp), mkLocal(vFac, "f64", sp), sp), sp), sp));
      out.push_back(std::move(expIf));

      auto rf = mkTern("f64", mkLocal(vNeg, "bool", sp),
                       mkBin("-", "f64", mkF64("0.0", sp), mkLocal(vVal, "f64", sp), sp), mkLocal(vVal, "f64", sp), sp);
      if (ft == "f16") {
        out.push_back(mkAssign(dst, ft, mkConv("f16", "checked", std::move(rf), sp), sp));
      } else if (ft == "f32") {
        out.push_back(mkAssign(dst, ft, mkConv("f32", "checked", std::move(rf), sp), sp));
      } else {
        out.push_back(mkAssign(dst, ft, std::move(rf), sp));
      }
      return;
    }
    if (ft == "string") {
      const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
      std::string psFn = ensureParseStrHelper(isSv, sp, createdFns, synthTypes, synthFns, nextTypeId);
      std::string srVar = fresh("__sr");
      std::vector<std::unique_ptr<HirExpr>> a;
      a.push_back(mkLocal("buf", inTy, sp));
      a.push_back(mkLocal("pos", "i32", sp));
      a.push_back(mkLocal("len", "i32", sp));
      out.push_back(mkVar(srVar, "sc_json_str_res", false, mkCall(psFn, "__json_parse_str", "sc_json_str_res", std::move(a), sp), sp));
      HirStmt badS; badS.kind = "if";
      badS.cond = mkNot(mkPropGet(mkLocal(srVar, "sc_json_str_res", sp), "sc_json_str_res", "ok", 0, "bool", sp), sp);
      badS.thenStmts.push_back(mkAssign("pos", "i32", mkPropGet(mkLocal(srVar, "sc_json_str_res", sp), "sc_json_str_res", "nextPos", 2, "i32", sp), sp));
      badS.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      out.push_back(std::move(badS));
      out.push_back(mkAssign(dst, "string", mkPropGet(mkLocal(srVar, "sc_json_str_res", sp), "sc_json_str_res", "value", 1, "string", sp), sp));
      out.push_back(mkAssign("pos", "i32", mkPropGet(mkLocal(srVar, "sc_json_str_res", sp), "sc_json_str_res", "nextPos", 2, "i32", sp), sp));
      return;
    }
    std::string elem; uint32_t n = 0;
    if (parseFixedArrayType(ft, elem, n)) {
      std::string vFa = fresh("__fa"), vAi = fresh("__ai"), vDone = fresh("__ad"), vEv = fresh("__ev");
      HirStmt oa; oa.kind = "if";
      oa.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('[', sp), sp), sp);
      oa.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      out.push_back(std::move(oa));
      out.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      emitSkipWs(out, isSv, sp);
      out.push_back(mkVar(vFa, ft, true, mkDefaultValue(ft, prog, sp), sp));
      out.push_back(mkVar(vAi, "i32", true, mkI32(0, sp), sp));
      out.push_back(mkVar(vDone, "bool", true, mkBool(false, sp), sp));
      HirStmt empA; empA.kind = "if";
      empA.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                        mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(']', sp), sp), sp);
      // FixedArray length N is always >= 1, so empty [] is an under-length error.
      empA.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      out.push_back(std::move(empA));

      HirStmt al; al.kind = "while"; al.cond = mkNot(mkLocal(vDone, "bool", sp), sp);
      emitSkipWs(al.body, isSv, sp);
      HirStmt ovA; ovA.kind = "if";
      ovA.cond = mkBin(">=", "bool", mkLocal(vAi, "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
      ovA.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      al.body.push_back(std::move(ovA));
      al.body.push_back(mkVar(vEv, elem, true, mkDefaultValue(elem, prog, sp), sp));
      emitParseValueInto(al.body, elem, vEv, errCfg, path, sp);
      auto eset = std::make_unique<HirExpr>();
      eset->kind = "elem_set"; eset->op = "="; eset->type = elem; eset->span = sp;
      eset->receiver = mkLocal(vFa, ft, sp);
      eset->args.push_back(mkLocal(vAi, "i32", sp)); eset->args.push_back(mkLocal(vEv, elem, sp));
      HirStmt ess; ess.kind = "expr"; ess.expr = std::move(eset); ess.span = sp;
      al.body.push_back(std::move(ess));
      al.body.push_back(mkAssign(vAi, "i32", mkBin("+", "i32", mkLocal(vAi, "i32", sp), mkI32(1, sp), sp), sp));
      emitSkipWs(al.body, isSv, sp);
      HirStmt sA; sA.kind = "if";
      sA.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(',', sp), sp), sp);
      sA.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      HirStmt eA; eA.kind = "if";
      eA.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(']', sp), sp), sp);
      HirStmt lenChk; lenChk.kind = "if";
      lenChk.cond = mkBin("!==", "bool", mkLocal(vAi, "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
      lenChk.thenStmts.push_back(mkErrRet(errCfg, path, sp));
      eA.thenStmts.push_back(std::move(lenChk));
      eA.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      eA.thenStmts.push_back(mkAssign(vDone, "bool", mkBool(true, sp), sp));
      eA.elseStmts.push_back(mkErrRet(errCfg, path, sp));
      sA.elseStmts.push_back(std::move(eA));
      al.body.push_back(std::move(sA));
      out.push_back(std::move(al));
      out.push_back(mkAssign(dst, ft, mkLocal(vFa, ft, sp), sp));
      return;
    }
    if (const HirTypeDecl *subTd = prog.findType(ft)) {
      if (subTd->kind == "value" || subTd->kind == "component" || subTd->kind == "interface") {
        const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
        std::string subFn = synthesizeObjDecoderAtFn(*subTd, sp);
        std::string subResTy = ensureJsonObjResType(*subTd, sp, createdFns, synthTypes, nextTypeId);
        std::string rVar = fresh("__subr");
        std::vector<std::unique_ptr<HirExpr>> a;
        a.push_back(mkLocal("buf", inTy, sp));
        a.push_back(mkLocal("pos", "i32", sp));
        a.push_back(mkLocal("len", "i32", sp));
        out.push_back(mkVar(rVar, subResTy, false, mkCall(subFn, "__json_obj", subResTy, std::move(a), sp), sp));
        HirStmt fail; fail.kind = "if";
        fail.cond = mkNot(mkPropGet(mkLocal(rVar, subResTy, sp), subResTy, "ok", 0, "bool", sp), sp);
        fail.thenStmts.push_back(mkAssign("pos", "i32",
                                          mkConv("i32", "wrap", mkPropGet(mkLocal(rVar, subResTy, sp), subResTy, "errorOffset", 3, "u32", sp), sp), sp));
        fail.thenStmts.push_back(mkErrRet(errCfg, path, sp));
        out.push_back(std::move(fail));
        out.push_back(mkAssign(dst, subTd->id, mkPropGet(mkLocal(rVar, subResTy, sp), subResTy, "value", 1, subTd->id, sp), sp));
        out.push_back(mkAssign("pos", "i32", mkPropGet(mkLocal(rVar, subResTy, sp), subResTy, "nextPos", 2, "i32", sp), sp));
        return;
      }
    }
    out.push_back(mkErrRet(errCfg, path, sp));
  }
};

} // namespace

std::string ensureJsonU16CharHelper(const HirSpan &sp,
                                    std::set<std::string> &createdFns,
                                    std::vector<HirFunction> &synthFns) {
  const std::string fnId = "sc_json_u16_char";
  if (!createdFns.insert(fnId).second) return fnId;

  HirFunction hf;
  hf.id = fnId; hf.name = "__json_u16_char";
  hf.kind = "function"; hf.returnType = "string"; hf.span = sp;
  hf.params.push_back({"cp", "i32", false, false, -1, nullptr});

  auto tbl = std::make_unique<HirExpr>();
  tbl->kind = "str_lit"; tbl->type = "string"; tbl->span = sp;
  tbl->codeUnits.resize(65536u);
  for (uint32_t i = 0; i < 65536u; ++i) tbl->codeUnits[i] = static_cast<uint16_t>(i);

  auto slice = std::make_unique<HirExpr>();
  slice->kind = "str_op"; slice->op = "slice"; slice->type = "string"; slice->span = sp;
  slice->receiver = std::move(tbl);
  slice->args.push_back(mkLocal("cp", "i32", sp));
  slice->args.push_back(mkBin("+", "i32", mkLocal("cp", "i32", sp), mkI32(1, sp), sp));
  hf.body.push_back(mkRet(std::move(slice), sp));

  synthFns.push_back(std::move(hf));
  return fnId;
}

std::string synthesizeJsonDecoderFn(const HirProgram &prog,
                                    const HirTypeDecl &td,
                                    const std::string &resTypeId,
                                    bool isSv,
                                    const HirSpan &sp,
                                    std::set<std::string> &createdFns,
                                    std::vector<HirTypeDecl> &synthTypes,
                                    std::vector<HirFunction> &synthFns,
                                    int32_t &nextTypeId,
                                    std::vector<HirDiagnostic> &diags) {
  std::string fnId = "sc_json_dec:" + sanitizeJsonId(td.name) + (isSv ? ":sv" : ":rs");
  if (!createdFns.insert(fnId).second) return fnId;

  JsonSynthCtx ctx{prog, isSv, createdFns, synthTypes, synthFns, nextTypeId, diags, {}, 0};
  std::string objFnId = ctx.synthesizeObjDecoderAtFn(td, sp);
  std::string objResId = ensureJsonObjResType(td, sp, createdFns, synthTypes, nextTypeId);
  const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
  JsonErrCfg errCfg{prog, resTypeId, td.id, /*isObjSubRes=*/false};

  HirFunction hf;
  hf.id = fnId; hf.name = "__json_decode_" + sanitizeJsonId(td.name) + (isSv ? "_sv" : "_rs");
  hf.kind = "function"; hf.returnType = resTypeId; hf.span = sp;
  hf.params.push_back({"buf", inTy, false, false, -1, nullptr});

  auto &b = hf.body;
  b.push_back(mkVar("len", "i32", false, mkByteLen("buf", isSv, sp), sp));
  b.push_back(mkVar("pos", "i32", true, mkI32(0, sp), sp));
  std::vector<std::unique_ptr<HirExpr>> a;
  a.push_back(mkLocal("buf", inTy, sp));
  a.push_back(mkI32(0, sp));
  a.push_back(mkLocal("len", "i32", sp));
  b.push_back(mkVar("r", objResId, false, mkCall(objFnId, "__json_obj", objResId, std::move(a), sp), sp));
  {
    HirStmt fail; fail.kind = "if";
    fail.cond = mkNot(mkPropGet(mkLocal("r", objResId, sp), objResId, "ok", 0, "bool", sp), sp);
    auto errObj = std::make_unique<HirExpr>(); errObj->kind = "object_lit"; errObj->type = resTypeId; errObj->span = sp;
    errObj->props.push_back({"ok", mkBool(false, sp), false});
    errObj->props.push_back({"value", mkDefaultValue(td.id, prog, sp), false});
    errObj->props.push_back({"errorOffset", mkPropGet(mkLocal("r", objResId, sp), objResId, "errorOffset", 3, "u32", sp), false});
    errObj->props.push_back({"errorPath", mkPropGet(mkLocal("r", objResId, sp), objResId, "errorPath", 4, "string", sp), false});
    fail.thenStmts.push_back(mkRet(std::move(errObj), sp));
    b.push_back(std::move(fail));
  }
  b.push_back(mkAssign("pos", "i32", mkPropGet(mkLocal("r", objResId, sp), objResId, "nextPos", 2, "i32", sp), sp));
  emitSkipWs(b, isSv, sp);
  {
    HirStmt tr; tr.kind = "if";
    tr.cond = mkBin("!==", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    tr.thenStmts.push_back(mkErrRet(errCfg, "$", sp));
    b.push_back(std::move(tr));
  }
  auto okObj = std::make_unique<HirExpr>(); okObj->kind = "object_lit"; okObj->type = resTypeId; okObj->span = sp;
  okObj->props.push_back({"ok", mkBool(true, sp), false});
  okObj->props.push_back({"value", mkPropGet(mkLocal("r", objResId, sp), objResId, "value", 1, td.id, sp), false});
  okObj->props.push_back({"errorOffset", mkU32(0, sp), false});
  okObj->props.push_back({"errorPath", mkStr("", sp), false});
  b.push_back(mkRet(std::move(okObj), sp));

  synthFns.push_back(std::move(hf));
  return fnId;
}

} // namespace tsfg::unified
