// SPDX-License-Identifier: MIT
// Zero-alloc FSM byte parser synthesizer for `JsonCodec.decode<T>(ReadSpan<u8> | StringView)`.
#include "schema-codec-lower.h"
#include <cstdint>

namespace tsfg::unified {

namespace {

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

std::unique_ptr<HirExpr> mkDefaultValue(const std::string &ty, const HirProgram &prog, const HirSpan &sp) {
  if (ty == "bool" || ty == "boolean") return mkBool(false, sp);
  if (ty == "f32" || ty == "f64" || ty == "number") {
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

HirStmt mkErrRet(const HirProgram &prog, const std::string &resTy, const std::string &tgtId,
                 const std::string &path, const HirSpan &sp) {
  auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = resTy; obj->span = sp;
  obj->props.push_back({"ok", mkBool(false, sp), false});
  obj->props.push_back({"value", mkDefaultValue(tgtId, prog, sp), false});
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

  // String
  HirStmt st; st.kind = "if";
  st.cond = mkBin("===", "bool", mkLocal("c", "i32", sp), mkI32('"', sp), sp);
  st.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  HirStmt sl; sl.kind = "while";
  sl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
  sl.body.push_back(mkVar("sc", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
  HirStmt esc; esc.kind = "if"; esc.cond = mkBin("===", "bool", mkLocal("sc", "i32", sp), mkI32('\\', sp), sp);
  esc.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(2, sp), sp), sp));
  esc.thenStmts.push_back(mkCont(sp));
  sl.body.push_back(std::move(esc));
  HirStmt q; q.kind = "if"; q.cond = mkBin("===", "bool", mkLocal("sc", "i32", sp), mkI32('"', sp), sp);
  q.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  q.thenStmts.push_back(mkBrk(sp));
  sl.body.push_back(std::move(q));
  sl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  st.thenStmts.push_back(std::move(sl));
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

  // Primitive token
  HirStmt pl; pl.kind = "while";
  pl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
  pl.body.push_back(mkVar("pc", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
  HirStmt et; et.kind = "if";
  et.cond = mkBin("||", "bool",
                  mkBin("||", "bool", mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(',', sp), sp),
                        mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32('}', sp), sp), sp),
                  mkBin("||", "bool", mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(']', sp), sp),
                        mkBin("||", "bool", mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32(' ', sp), sp),
                              mkBin("===", "bool", mkLocal("pc", "i32", sp), mkI32('\n', sp), sp), sp), sp), sp);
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

void emitParseScalarInto(const HirProgram &prog, std::vector<HirStmt> &out,
                         const std::string &ft, const std::string &dst, bool isSv,
                         const std::string &resTy, const std::string &tgtId,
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
    ifF.elseStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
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
    out.push_back(mkVar("neg", "bool", true, mkBool(false, sp), sp));
    HirStmt sgn; sgn.kind = "if";
    sgn.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '-'), sp);
    if (!isS) sgn.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    else {
      sgn.thenStmts.push_back(mkAssign("neg", "bool", mkBool(true, sp), sp));
      sgn.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    }
    out.push_back(std::move(sgn));
    out.push_back(mkVar("digits", "i32", true, mkI32(0, sp), sp));
    out.push_back(mkVar("acc", "u64", true, mkU64(0, sp), sp));
    out.push_back(mkVar("maxMag", "u64", false,
                        isS ? mkTern("u64", mkLocal("neg", "bool", sp), mkU64(pMax + 1ULL, sp), mkU64(pMax, sp), sp) : mkU64(pMax, sp), sp));
    HirStmt dl; dl.kind = "while";
    dl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    dl.body.push_back(mkVar("db", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
    HirStmt nd; nd.kind = "if";
    nd.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal("db", "i32", sp), mkI32('0', sp), sp),
                    mkBin(">", "bool", mkLocal("db", "i32", sp), mkI32('9', sp), sp), sp);
    nd.thenStmts.push_back(mkBrk(sp));
    dl.body.push_back(std::move(nd));
    dl.body.push_back(mkVar("dv", "u64", false, mkConv("u64", "wrap", mkBin("-", "i32", mkLocal("db", "i32", sp), mkI32('0', sp), sp), sp), sp));
    HirStmt ov; ov.kind = "if";
    ov.cond = mkBin(">", "bool", mkLocal("acc", "u64", sp),
                    mkBin("/", "u64", mkBin("-", "u64", mkLocal("maxMag", "u64", sp), mkLocal("dv", "u64", sp), sp), mkU64(10, sp), sp), sp);
    ov.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    dl.body.push_back(std::move(ov));
    dl.body.push_back(mkAssign("acc", "u64", mkBin("+", "u64", mkBin("*", "u64", mkLocal("acc", "u64", sp), mkU64(10, sp), sp), mkLocal("dv", "u64", sp), sp), sp));
    dl.body.push_back(mkAssign("digits", "i32", mkBin("+", "i32", mkLocal("digits", "i32", sp), mkI32(1, sp), sp), sp));
    dl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    out.push_back(std::move(dl));
    HirStmt noD; noD.kind = "if"; noD.cond = mkBin("===", "bool", mkLocal("digits", "i32", sp), mkI32(0, sp), sp);
    noD.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    out.push_back(std::move(noD));
    HirStmt bf; bf.kind = "if";
    bf.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                    mkBin("||", "bool", byteEq(0, '.'), mkBin("||", "bool", byteEq(0, 'e'), byteEq(0, 'E'), sp), sp), sp);
    bf.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    out.push_back(std::move(bf));
    if (isS) {
      auto sv = mkTern("i64", mkLocal("neg", "bool", sp),
                       mkBin("-", "i64", mkConv("i64", "wrap", mkU64(0, sp), sp), mkConv("i64", "wrap", mkLocal("acc", "u64", sp), sp), sp),
                       mkConv("i64", "wrap", mkLocal("acc", "u64", sp), sp), sp);
      out.push_back(mkAssign(dst, ft, ft == "i64" ? std::move(sv) : mkConv(ft, "wrap", std::move(sv), sp), sp));
    } else {
      out.push_back(mkAssign(dst, ft, ft == "u64" ? mkLocal("acc", "u64", sp) : mkConv(ft, "wrap", mkLocal("acc", "u64", sp), sp), sp));
    }
    return;
  }
  if (isFloatScalarType(ft)) {
    out.push_back(mkVar("fneg", "bool", true, mkBool(false, sp), sp));
    HirStmt sgn; sgn.kind = "if";
    sgn.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '-'), sp);
    sgn.thenStmts.push_back(mkAssign("fneg", "bool", mkBool(true, sp), sp));
    sgn.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    out.push_back(std::move(sgn));
    out.push_back(mkVar("fval", "f64", true, mkF64("0.0", sp), sp));
    out.push_back(mkVar("fdig", "i32", true, mkI32(0, sp), sp));
    HirStmt il; il.kind = "while";
    il.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    il.body.push_back(mkVar("fb", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
    HirStmt nd; nd.kind = "if";
    nd.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal("fb", "i32", sp), mkI32('0', sp), sp),
                    mkBin(">", "bool", mkLocal("fb", "i32", sp), mkI32('9', sp), sp), sp);
    nd.thenStmts.push_back(mkBrk(sp));
    il.body.push_back(std::move(nd));
    il.body.push_back(mkAssign("fval", "f64", mkBin("+", "f64", mkBin("*", "f64", mkLocal("fval", "f64", sp), mkF64("10.0", sp), sp),
                                                    mkConv("f64", "checked", mkBin("-", "i32", mkLocal("fb", "i32", sp), mkI32('0', sp), sp), sp), sp), sp));
    il.body.push_back(mkAssign("fdig", "i32", mkBin("+", "i32", mkLocal("fdig", "i32", sp), mkI32(1, sp), sp), sp));
    il.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    out.push_back(std::move(il));
    HirStmt noD; noD.kind = "if"; noD.cond = mkBin("===", "bool", mkLocal("fdig", "i32", sp), mkI32(0, sp), sp);
    noD.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    out.push_back(std::move(noD));
    HirStmt dot; dot.kind = "if";
    dot.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp), byteEq(0, '.'), sp);
    dot.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    dot.thenStmts.push_back(mkVar("scale", "f64", true, mkF64("0.1", sp), sp));
    dot.thenStmts.push_back(mkVar("frdig", "i32", true, mkI32(0, sp), sp));
    HirStmt fl; fl.kind = "while"; fl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    fl.body.push_back(mkVar("frb", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
    HirStmt fnd; fnd.kind = "if";
    fnd.cond = mkBin("||", "bool", mkBin("<", "bool", mkLocal("frb", "i32", sp), mkI32('0', sp), sp),
                     mkBin(">", "bool", mkLocal("frb", "i32", sp), mkI32('9', sp), sp), sp);
    fnd.thenStmts.push_back(mkBrk(sp));
    fl.body.push_back(std::move(fnd));
    fl.body.push_back(mkAssign("fval", "f64", mkBin("+", "f64", mkLocal("fval", "f64", sp),
                                                    mkBin("*", "f64", mkConv("f64", "checked", mkBin("-", "i32", mkLocal("frb", "i32", sp), mkI32('0', sp), sp), sp),
                                                          mkLocal("scale", "f64", sp), sp), sp), sp));
    fl.body.push_back(mkAssign("scale", "f64", mkBin("*", "f64", mkLocal("scale", "f64", sp), mkF64("0.1", sp), sp), sp));
    fl.body.push_back(mkAssign("frdig", "i32", mkBin("+", "i32", mkLocal("frdig", "i32", sp), mkI32(1, sp), sp), sp));
    fl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    dot.thenStmts.push_back(std::move(fl));
    HirStmt nfr; nfr.kind = "if"; nfr.cond = mkBin("===", "bool", mkLocal("frdig", "i32", sp), mkI32(0, sp), sp);
    nfr.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    dot.thenStmts.push_back(std::move(nfr));
    out.push_back(std::move(dot));
    auto rf = mkTern("f64", mkLocal("fneg", "bool", sp),
                     mkBin("-", "f64", mkF64("0.0", sp), mkLocal("fval", "f64", sp), sp), mkLocal("fval", "f64", sp), sp);
    out.push_back(mkAssign(dst, ft, ft == "f32" ? mkConv("f32", "checked", std::move(rf), sp) : std::move(rf), sp));
    return;
  }
  if (ft == "string") {
    HirStmt q; q.kind = "if";
    q.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                   mkNot(byteEq(0, '"'), sp), sp);
    q.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    out.push_back(std::move(q));
    out.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    out.push_back(mkVar("strStart", "i32", false, mkLocal("pos", "i32", sp), sp));
    out.push_back(mkVar("strClosed", "bool", true, mkBool(false, sp), sp));
    HirStmt sl; sl.kind = "while"; sl.cond = mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    sl.body.push_back(mkVar("sb", "i32", false, mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), sp));
    HirStmt ctrl; ctrl.kind = "if"; ctrl.cond = mkBin("<", "bool", mkLocal("sb", "i32", sp), mkI32(32, sp), sp);
    ctrl.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    sl.body.push_back(std::move(ctrl));
    HirStmt endQ; endQ.kind = "if"; endQ.cond = mkBin("===", "bool", mkLocal("sb", "i32", sp), mkI32('"', sp), sp);
    endQ.thenStmts.push_back(mkAssign("strClosed", "bool", mkBool(true, sp), sp));
    endQ.thenStmts.push_back(mkBrk(sp));
    sl.body.push_back(std::move(endQ));
    sl.body.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    out.push_back(std::move(sl));
    HirStmt unc; unc.kind = "if"; unc.cond = mkNot(mkLocal("strClosed", "bool", sp), sp);
    unc.thenStmts.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
    out.push_back(std::move(unc));
    if (isSv) {
      auto slice = std::make_unique<HirExpr>();
      slice->kind = "str_op"; slice->op = "slice"; slice->type = "string"; slice->span = sp;
      auto toStr = std::make_unique<HirExpr>();
      toStr->kind = "string_view"; toStr->op = "to_string"; toStr->type = "string"; toStr->span = sp;
      toStr->left = mkLocal("buf", "StringView", sp);
      slice->receiver = std::move(toStr);
      slice->args.push_back(mkLocal("strStart", "i32", sp));
      slice->args.push_back(mkLocal("pos", "i32", sp));
      out.push_back(mkAssign(dst, "string", std::move(slice), sp));
    } else {
      out.push_back(mkAssign(dst, "string", mkStr("", sp), sp));
    }
    out.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
    return;
  }
  out.push_back(mkErrRet(prog, resTy, tgtId, path, sp));
}

} // namespace

std::string synthesizeJsonDecoderFn(const HirProgram &prog,
                                    const HirTypeDecl &td,
                                    const std::string &resTypeId,
                                    bool isSv,
                                    const HirSpan &sp,
                                    std::set<std::string> &createdFns,
                                    std::vector<HirFunction> &synthFns) {
  std::string fnId = "sc_json_dec:" + sanitizeJsonId(td.name) + (isSv ? ":sv" : ":rs");
  if (!createdFns.insert(fnId).second) return fnId;

  const std::string inTy = isSv ? "StringView" : "ReadSpan<u8>";
  const std::string skipFnId = ensureSkipHelper(isSv, sp, createdFns, synthFns);

  HirFunction hf;
  hf.id = fnId; hf.name = "__json_decode_" + sanitizeJsonId(td.name) + (isSv ? "_sv" : "_rs");
  hf.kind = "function"; hf.returnType = resTypeId; hf.span = sp;
  hf.params.push_back({"buf", inTy, false, false, -1, nullptr});

  auto &b = hf.body;
  b.push_back(mkVar("len", "i32", false, mkByteLen("buf", isSv, sp), sp));
  b.push_back(mkVar("pos", "i32", true, mkI32(0, sp), sp));
  b.push_back(mkVar("out", td.id, true, mkDefaultValue(td.id, prog, sp), sp));
  emitSkipWs(b, isSv, sp);

  {
    HirStmt o; o.kind = "if";
    o.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                   mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('{', sp), sp), sp);
    o.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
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
    q.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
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
    km.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
    lb.push_back(std::move(km));
  }
  lb.push_back(mkVar("kl", "i32", false, mkBin("-", "i32", mkLocal("pos", "i32", sp), mkLocal("ks", "i32", sp), sp), sp));
  lb.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
  emitSkipWs(lb, isSv, sp);
  {
    HirStmt col; col.kind = "if";
    col.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                     mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(':', sp), sp), sp);
    col.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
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
    std::string elem; uint32_t n = 0;
    if (parseFixedArrayType(f.type, elem, n) &&
        (isIntScalarType(elem) || isFloatScalarType(elem) || elem == "bool" || elem == "boolean")) {
      auto &tb = br.thenStmts;
      HirStmt oa; oa.kind = "if";
      oa.cond = mkBin("||", "bool", mkBin(">=", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("!==", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32('[', sp), sp), sp);
      oa.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$." + f.name, sp));
      tb.push_back(std::move(oa));
      tb.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      emitSkipWs(tb, isSv, sp);
      tb.push_back(mkVar("fa", f.type, true, mkDefaultValue(f.type, prog, sp), sp));
      tb.push_back(mkVar("ai", "i32", true, mkI32(0, sp), sp));
      tb.push_back(mkVar("arrDone", "bool", true, mkBool(false, sp), sp));
      HirStmt empA; empA.kind = "if";
      empA.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                        mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(']', sp), sp), sp);
      empA.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      empA.thenStmts.push_back(mkAssign("arrDone", "bool", mkBool(true, sp), sp));
      tb.push_back(std::move(empA));
      HirStmt al; al.kind = "while"; al.cond = mkNot(mkLocal("arrDone", "bool", sp), sp);
      emitSkipWs(al.body, isSv, sp);
      HirStmt ovA; ovA.kind = "if";
      ovA.cond = mkBin(">=", "bool", mkLocal("ai", "i32", sp), mkI32(static_cast<int32_t>(n), sp), sp);
      ovA.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$." + f.name, sp));
      al.body.push_back(std::move(ovA));
      al.body.push_back(mkVar("ev", elem, true, mkDefaultValue(elem, prog, sp), sp));
      emitParseScalarInto(prog, al.body, elem, "ev", isSv, resTypeId, td.id, "$." + f.name, sp);
      auto eset = std::make_unique<HirExpr>();
      eset->kind = "elem_set"; eset->op = "="; eset->type = elem; eset->span = sp;
      eset->receiver = mkLocal("fa", f.type, sp);
      eset->args.push_back(mkLocal("ai", "i32", sp)); eset->args.push_back(mkLocal("ev", elem, sp));
      HirStmt ess; ess.kind = "expr"; ess.expr = std::move(eset); ess.span = sp;
      al.body.push_back(std::move(ess));
      al.body.push_back(mkAssign("ai", "i32", mkBin("+", "i32", mkLocal("ai", "i32", sp), mkI32(1, sp), sp), sp));
      emitSkipWs(al.body, isSv, sp);
      HirStmt sA; sA.kind = "if";
      sA.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(',', sp), sp), sp);
      sA.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      HirStmt eA; eA.kind = "if";
      eA.cond = mkBin("&&", "bool", mkBin("<", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp),
                      mkBin("===", "bool", mkByteAt("buf", isSv, mkLocal("pos", "i32", sp), sp), mkI32(']', sp), sp), sp);
      eA.thenStmts.push_back(mkAssign("pos", "i32", mkBin("+", "i32", mkLocal("pos", "i32", sp), mkI32(1, sp), sp), sp));
      eA.thenStmts.push_back(mkAssign("arrDone", "bool", mkBool(true, sp), sp));
      eA.elseStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$." + f.name, sp));
      sA.elseStmts.push_back(std::move(eA));
      al.body.push_back(std::move(sA));
      tb.push_back(std::move(al));
      tb.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f.name, f.index, f.type, mkLocal("fa", f.type, sp), sp));
    } else {
      std::string tv = "__fv_" + sanitizeJsonId(f.name);
      br.thenStmts.push_back(mkVar(tv, f.type, true, mkDefaultValue(f.type, prog, sp), sp));
      emitParseScalarInto(prog, br.thenStmts, f.type, tv, isSv, resTypeId, td.id, "$." + f.name, sp);
      br.thenStmts.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f.name, f.index, f.type, mkLocal(tv, f.type, sp), sp));
    }
    elseSlot->push_back(std::move(br));
    elseSlot = &elseSlot->back().elseStmts;
  }
  {
    auto call = std::make_unique<HirExpr>();
    call->kind = "call"; call->target = skipFnId; call->name = "__json_skip"; call->op = "__json_skip";
    call->type = "i32"; call->span = sp;
    call->args.push_back(mkLocal("buf", inTy, sp));
    call->args.push_back(mkLocal("pos", "i32", sp));
    call->args.push_back(mkLocal("len", "i32", sp));
    elseSlot->push_back(mkVar("np", "i32", false, std::move(call), sp));
    HirStmt bs; bs.kind = "if"; bs.cond = mkBin("<", "bool", mkLocal("np", "i32", sp), mkI32(0, sp), sp);
    bs.thenStmts.push_back(mkAssign("pos", "i32", mkBin("-", "i32", mkI32(-1, sp), mkLocal("np", "i32", sp), sp), sp));
    bs.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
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
    endO.elseStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
    sep.elseStmts.push_back(std::move(endO));
    lb.push_back(std::move(sep));
  }
  b.push_back(std::move(loop));
  emitSkipWs(b, isSv, sp);
  {
    HirStmt tr; tr.kind = "if";
    tr.cond = mkBin("!==", "bool", mkLocal("pos", "i32", sp), mkLocal("len", "i32", sp), sp);
    tr.thenStmts.push_back(mkErrRet(prog, resTypeId, td.id, "$", sp));
    b.push_back(std::move(tr));
  }
  auto okObj = std::make_unique<HirExpr>(); okObj->kind = "object_lit"; okObj->type = resTypeId; okObj->span = sp;
  okObj->props.push_back({"ok", mkBool(true, sp), false});
  okObj->props.push_back({"value", mkLocal("out", td.id, sp), false});
  okObj->props.push_back({"errorOffset", mkU32(0, sp), false});
  okObj->props.push_back({"errorPath", mkStr("", sp), false});
  b.push_back(mkRet(std::move(okObj), sp));

  synthFns.push_back(std::move(hf));
  return fnId;
}

} // namespace tsfg::unified
