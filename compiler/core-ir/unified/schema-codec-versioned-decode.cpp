// SPDX-License-Identifier: MIT
// Wave P4-3 `VersionedCodec<T>` ("TSFGVC01"): fast-path & evolution decoder lowering.
#include "schema-codec-versioned-internal.h"

namespace tsfg::unified::vci {

std::unique_ptr<HirExpr> VcLowerer::emitReadScalarAs(VcWireKind wk, const HirSpan &sp) {
  switch (wk) {
  case VC_KIND_BOOL: return mkBin("!==", "bool", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkU32(0, sp), sp);
  case VC_KIND_U8: return mkConv("u8", "wrap", mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
  case VC_KIND_I8: return mkConv("i8", "wrap", mkByteOp("readI8", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
  case VC_KIND_U16: return mkConv("u16", "wrap", mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
  case VC_KIND_I16: return mkConv("i16", "wrap", mkByteOp("readI16LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
  case VC_KIND_F16: return mkConv("f16", "reinterpret", mkConv("u16", "wrap", mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp), sp);
  case VC_KIND_I32: case VC_KIND_FX32: return mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp);
  case VC_KIND_U32: return mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp);
  case VC_KIND_I64: case VC_KIND_FX64: return mkByteOp("readI64LE", "i64", mkLocal("r", "ByteReader", sp), nullptr, sp);
  case VC_KIND_U64: case VC_KIND_HANDLE: return mkByteOp("readU64LE", "u64", mkLocal("r", "ByteReader", sp), nullptr, sp);
  case VC_KIND_F32: return mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp);
  case VC_KIND_F64: return mkByteOp("readF64LE", "f64", mkLocal("r", "ByteReader", sp), nullptr, sp);
  default: return mkI32(0, sp);
  }
}

std::unique_ptr<HirExpr> VcLowerer::emitWidenedScalarRead(VcWireKind srcWk, VcWireKind dstWk,
                                                          const std::string &dstRunTy, const HirSpan &sp) {
  if (srcWk == dstWk) return emitReadScalarAs(dstWk, sp);
  if (srcWk == VC_KIND_FX32 && dstWk == VC_KIND_FX64) {
    auto raw = mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp);
    return mkBin("<<", "i64", mkConv("i64", "checked", std::move(raw), sp), mkI64(16, sp), sp);
  }
  std::string target = normalizeFxStr(stripNullish(dstRunTy));
  if (target == "number") target = "f64";
  if (target == "isize") target = "i64";
  if (target == "usize") target = "u64";
  auto srcVal = emitReadScalarAs(srcWk, sp);
  return srcVal->type == target ? std::move(srcVal) : mkConv(target, "checked", std::move(srcVal), sp);
}

std::unique_ptr<HirExpr> VcLowerer::emitDecodePayloadWithWireKind(std::vector<HirStmt> &out,
                                                                  VcWireKind wireKind,
                                                                  const std::string &logTy,
                                                                  const std::string &runTy,
                                                                  const std::string &slotEndVar,
                                                                  const HirSpan &sp) {
  VcWireKind dstWk = classifyWireKind(logTy, runTy);
  if (wireKind != dstWk) {
    if (canLosslesslyWiden(wireKind, dstWk)) return emitWidenedScalarRead(wireKind, dstWk, runTy, sp);
    out.push_back(mkTrapBounds(sp));
    std::set<std::string> v; return mkVcDefaultValue(runTy, prog, sp, v);
  }
  switch (dstWk) {
  case VC_KIND_BOOL: case VC_KIND_U8: case VC_KIND_I8: case VC_KIND_U16: case VC_KIND_I16:
  case VC_KIND_F16: case VC_KIND_I32: case VC_KIND_U32: case VC_KIND_I64: case VC_KIND_U64:
  case VC_KIND_F32: case VC_KIND_F64: case VC_KIND_FX32: case VC_KIND_FX64: case VC_KIND_HANDLE:
    return emitReadScalarAs(dstWk, sp);
  case VC_KIND_STRING: {
    std::vector<std::unique_ptr<HirExpr>> a; a.push_back(mkLocal("r", "ByteReader", sp));
    return mkCall(binReadUtf8FnId, "__bin_read_utf8", "string", std::move(a), sp);
  }
  case VC_KIND_VEC2F: case VC_KIND_VEC3F: case VC_KIND_VEC4F: {
    int n = (dstWk == VC_KIND_VEC2F) ? 2 : (dstWk == VC_KIND_VEC3F ? 3 : 4);
    std::vector<std::unique_ptr<HirExpr>> a;
    for (int i = 0; i < n; ++i) {
      std::string vn = fresh("__vc_vf");
      out.push_back(mkVar(vn, "f32", false, mkByteOp("readF32LE", "f32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
      a.push_back(mkLocal(vn, "f32", sp));
    }
    return mkVecOp(dstWk == VC_KIND_VEC2F ? "vec2f" : (dstWk == VC_KIND_VEC3F ? "vec3f" : "vec4f"),
                   dstWk == VC_KIND_VEC2F ? "Vec2f" : (dstWk == VC_KIND_VEC3F ? "Vec3f" : "Vec4f"), std::move(a), sp);
  }
  case VC_KIND_QUATF: {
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
    out.push_back(mkVar(qs, "f32", false, mkMath1("fround", "f32", mkMath1("sqrt", "f64", mkConv("f64", "checked", std::move(sq), sp), sp), sp), sp));
    out.push_back(mkVar(qres, "Quatf", true, mkVecOp("quatfIdentity", "Quatf", {}, sp), sp));
    HirStmt ifP; ifP.kind = "if"; ifP.span = sp;
    auto z0 = std::make_unique<HirExpr>(); z0->kind = "float_lit"; z0->type = "f32"; z0->floatVal = "0.0"; z0->span = sp;
    ifP.cond = mkBin(">", "bool", mkLocal(qs, "f32", sp), std::move(z0), sp);
    std::string qinv = fresh("__qinv"), qang = fresh("__qang");
    auto one = std::make_unique<HirExpr>(); one->kind = "float_lit"; one->type = "f32"; one->floatVal = "1.0"; one->span = sp;
    auto two = std::make_unique<HirExpr>(); two->kind = "float_lit"; two->type = "f64"; two->floatVal = "2.0"; two->span = sp;
    ifP.thenStmts.push_back(mkVar(qinv, "f32", false, mkBin("/", "f32", std::move(one), mkLocal(qs, "f32", sp), sp), sp));
    ifP.thenStmts.push_back(mkVar(qang, "f32", false, mkMath1("fround", "f32", mkBin("*", "f64", std::move(two),
                                  mkMath2("atan2", "f64", mkConv("f64", "checked", mkLocal(qs, "f32", sp), sp),
                                          mkConv("f64", "checked", mkLocal(qw, "f32", sp), sp), sp), sp), sp), sp));
    std::vector<std::unique_ptr<HirExpr>> ax;
    ax.push_back(mkBin("*", "f32", mkLocal(qx, "f32", sp), mkLocal(qinv, "f32", sp), sp));
    ax.push_back(mkBin("*", "f32", mkLocal(qy, "f32", sp), mkLocal(qinv, "f32", sp), sp));
    ax.push_back(mkBin("*", "f32", mkLocal(qz, "f32", sp), mkLocal(qinv, "f32", sp), sp));
    std::vector<std::unique_ptr<HirExpr>> qa;
    qa.push_back(mkVecOp("vec3f", "Vec3f", std::move(ax), sp)); qa.push_back(mkLocal(qang, "f32", sp));
    ifP.thenStmts.push_back(mkAssign(qres, "Quatf", mkVecOp("quatfFromAxisAngle", "Quatf", std::move(qa), sp), sp));
    out.push_back(std::move(ifP));
    return mkLocal(qres, "Quatf", sp);
  }
  case VC_KIND_MAT4F:
    addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.decode does not support arbitrary Mat4f without a runtime 16-float Mat4f constructor", sp);
    return mkVecOp("mat4fIdentity", "Mat4f", {}, sp);
  case VC_KIND_VEC2FX: case VC_KIND_VEC3FX: {
    std::string vt = stripNullish(logTy); ensureFxVecType(vt);
    auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = vt; obj->span = sp;
    obj->props.push_back({"x", mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), false});
    obj->props.push_back({"y", mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), false});
    if (vt == "Vec3fx") obj->props.push_back({"z", mkByteOp("readI32LE", "i32", mkLocal("r", "ByteReader", sp), nullptr, sp), false});
    return obj;
  }
  case VC_KIND_FIXED_ARRAY: {
    std::string le, re, dummy; uint32_t targetN = 0;
    std::tie(le, re) = resolveArrayElemPair(logTy, runTy);
    if (!parseFixedArrayType(stripNullish(runTy), dummy, targetN)) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec invalid FixedArray '" + logTy + "'", sp);
      std::set<std::string> v; return mkVcDefaultValue(runTy, prog, sp, v);
    }
    std::string vArr = fresh("__vc_fa"), vCnt = fresh("__vc_fc"), vEwk = fresh("__vc_fe"), vCopy = fresh("__vc_fk");
    std::set<std::string> vSet;
    out.push_back(mkVar(vArr, stripNullish(runTy), true, mkVcDefaultValue(stripNullish(runTy), prog, sp, vSet), sp));
    out.push_back(mkVar(vCnt, "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    out.push_back(mkVar(vEwk, "u32", false, mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); out.push_back(std::move(d)); }
    { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); out.push_back(std::move(d)); }
    auto tr = std::make_unique<HirExpr>(); tr->kind = "ternary"; tr->type = "u32"; tr->span = sp;
    tr->cond = mkBin("<", "bool", mkLocal(vCnt, "u32", sp), mkU32(targetN, sp), sp);
    tr->thenExpr = mkLocal(vCnt, "u32", sp); tr->elseExpr = mkU32(targetN, sp);
    out.push_back(mkVar(vCopy, "u32", false, std::move(tr), sp));
    emitElemReadDispatch(out, vArr, stripNullish(runTy), vEwk, vCopy, le, re, classifyWireKind(le, re), sp);
    if (!slotEndVar.empty()) {
      HirStmt sk; sk.kind = "if"; sk.span = sp;
      sk.cond = mkBin(">", "bool", mkLocal(vCnt, "u32", sp), mkU32(targetN, sp), sp);
      HirStmt ss; ss.kind = "expr"; ss.span = sp; ss.expr = mkByteOp("seek", "void", mkLocal("r", "ByteReader", sp), mkLocal(slotEndVar, "u32", sp), sp);
      sk.thenStmts.push_back(std::move(ss)); out.push_back(std::move(sk));
    }
    return mkLocal(vArr, stripNullish(runTy), sp);
  }
  case VC_KIND_SMALL_VEC: {
    uint32_t cap = 0; std::string dataArrTy, le, re;
    std::tie(le, re) = resolveSmallVecElemPair(logTy, runTy, cap, dataArrTy);
    const HirTypeDecl *svTd = prog.findType(stripNullish(runTy));
    if (!svTd || cap == 0 || dataArrTy.empty()) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec invalid SmallVec '" + logTy + "'", sp);
      std::set<std::string> v; return mkVcDefaultValue(runTy, prog, sp, v);
    }
    std::string vArr = fresh("__vc_sa"), vLen = fresh("__vc_sl"), vEwk = fresh("__vc_se");
    std::set<std::string> vSet;
    out.push_back(mkVar(vArr, dataArrTy, true, mkVcDefaultValue(dataArrTy, prog, sp, vSet), sp));
    out.push_back(mkVar(vLen, "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    out.push_back(mkVar(vEwk, "u32", false, mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); out.push_back(std::move(d)); }
    { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); out.push_back(std::move(d)); }
    HirStmt chk; chk.kind = "if"; chk.span = sp;
    chk.cond = mkBin(">", "bool", mkLocal(vLen, "u32", sp), mkU32(cap, sp), sp);
    chk.thenStmts.push_back(mkTrapBounds(sp)); out.push_back(std::move(chk));
    emitElemReadDispatch(out, vArr, dataArrTy, vEwk, vLen, le, re, classifyWireKind(le, re), sp);
    auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = svTd->id; obj->span = sp;
    obj->props.push_back({"data", mkLocal(vArr, dataArrTy, sp), false});
    obj->props.push_back({"len", mkLocal(vLen, "u32", sp), false});
    return obj;
  }
  case VC_KIND_BIT_SET: {
    const HirTypeDecl *bsTd = prog.findType(stripNullish(runTy));
    std::string wordsTy; uint32_t wordCount = 0;
    if (bsTd) for (const auto &sf : bsTd->fields) {
      if (sf.name == "words") { wordsTy = sf.type; std::string d; (void)parseFixedArrayType(sf.type, d, wordCount); break; }
    }
    if (!bsTd || wordCount == 0) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec invalid BitSet '" + logTy + "'", sp);
      std::set<std::string> v; return mkVcDefaultValue(runTy, prog, sp, v);
    }
    std::string vW = fresh("__vc_bw"), vCnt = fresh("__vc_bc"), vCopy = fresh("__vc_bk"), vI = fresh("__vc_i");
    std::set<std::string> vSet;
    out.push_back(mkVar(vW, wordsTy, true, mkVcDefaultValue(wordsTy, prog, sp, vSet), sp));
    out.push_back(mkVar(vCnt, "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    HirStmt ov; ov.kind = "if"; ov.span = sp;
    ov.cond = mkBin(">", "bool", mkLocal(vCnt, "u32", sp),
                    mkBin("/", "u32", mkByteOp("remaining", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkU32(8, sp), sp), sp);
    ov.thenStmts.push_back(mkTrapBounds(sp)); out.push_back(std::move(ov));
    auto tr = std::make_unique<HirExpr>(); tr->kind = "ternary"; tr->type = "u32"; tr->span = sp;
    tr->cond = mkBin("<", "bool", mkLocal(vCnt, "u32", sp), mkU32(wordCount, sp), sp);
    tr->thenExpr = mkLocal(vCnt, "u32", sp); tr->elseExpr = mkU32(wordCount, sp);
    out.push_back(mkVar(vCopy, "u32", false, std::move(tr), sp));
    out.push_back(mkVar(vI, "u32", true, mkU32(0, sp), sp));
    HirStmt lp; lp.kind = "while"; lp.span = sp;
    lp.cond = mkBin("<", "bool", mkLocal(vI, "u32", sp), mkLocal(vCopy, "u32", sp), sp);
    auto es = std::make_unique<HirExpr>(); es->kind = "elem_set"; es->op = "="; es->type = "u64";
    es->receiver = mkLocal(vW, wordsTy, sp); es->args.push_back(mkLocal(vI, "u32", sp));
    es->args.push_back(mkByteOp("readU64LE", "u64", mkLocal("r", "ByteReader", sp), nullptr, sp)); es->span = sp;
    HirStmt ess; ess.kind = "expr"; ess.expr = std::move(es); ess.span = sp; lp.body.push_back(std::move(ess));
    lp.body.push_back(mkAssign(vI, "u32", mkBin("+", "u32", mkLocal(vI, "u32", sp), mkU32(1, sp), sp), sp));
    out.push_back(std::move(lp));
    if (!slotEndVar.empty()) {
      HirStmt sk; sk.kind = "if"; sk.span = sp;
      sk.cond = mkBin(">", "bool", mkLocal(vCnt, "u32", sp), mkU32(wordCount, sp), sp);
      HirStmt ss; ss.kind = "expr"; ss.span = sp; ss.expr = mkByteOp("seek", "void", mkLocal("r", "ByteReader", sp), mkLocal(slotEndVar, "u32", sp), sp);
      sk.thenStmts.push_back(std::move(ss)); out.push_back(std::move(sk));
    }
    auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = bsTd->id; obj->span = sp;
    obj->props.push_back({"words", mkLocal(vW, wordsTy, sp), false});
    return obj;
  }
  case VC_KIND_STRUCT:
  case VC_KIND_TAGGED_UNION: {
    const HirTypeDecl *sub = resolveVcTargetType(prog, vtInfo, runTy);
    if (!sub) {
      addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec cannot resolve type '" + logTy + "'", sp);
      std::set<std::string> v; return mkVcDefaultValue(runTy, prog, sp, v);
    }
    std::vector<std::unique_ptr<HirExpr>> a; a.push_back(mkLocal("r", "ByteReader", sp));
    return mkCall(ensureDecodeFn(*sub, "", sp), "__vc_dec", sub->id, std::move(a), sp);
  }
  default:
    addVcDiag(diags, "r03-codec-unsupported-type", "VersionedCodec.decode does not support field type '" + logTy + "'", sp);
    std::set<std::string> v; return mkVcDefaultValue(runTy, prog, sp, v);
  }
}

void VcLowerer::emitElemReadDispatch(std::vector<HirStmt> &out, const std::string &arrVar,
                                     const std::string &arrTy, const std::string &ewkVar,
                                     const std::string &countVar, const std::string &le,
                                     const std::string &re, VcWireKind expEwk, const HirSpan &sp) {
  auto emitLoop = [&](VcWireKind srcWk) -> std::vector<HirStmt> {
    std::vector<HirStmt> st;
    std::string vI = fresh("__vc_ei");
    st.push_back(mkVar(vI, "u32", true, mkU32(0, sp), sp));
    HirStmt lp; lp.kind = "while"; lp.span = sp;
    lp.cond = mkBin("<", "bool", mkLocal(vI, "u32", sp), mkLocal(countVar, "u32", sp), sp);
    auto ev = emitDecodePayloadWithWireKind(lp.body, srcWk, le, re, "", sp);
    auto es = std::make_unique<HirExpr>(); es->kind = "elem_set"; es->op = "="; es->type = re;
    es->receiver = mkLocal(arrVar, arrTy, sp); es->args.push_back(mkLocal(vI, "u32", sp));
    es->args.push_back(std::move(ev)); es->span = sp;
    HirStmt ess; ess.kind = "expr"; ess.expr = std::move(es); ess.span = sp; lp.body.push_back(std::move(ess));
    lp.body.push_back(mkAssign(vI, "u32", mkBin("+", "u32", mkLocal(vI, "u32", sp), mkU32(1, sp), sp), sp));
    st.push_back(std::move(lp));
    return st;
  };
  HirStmt root; root.kind = "if"; root.span = sp;
  root.cond = mkBin("===", "bool", mkLocal(ewkVar, "u32", sp), mkU32(static_cast<uint32_t>(expEwk), sp), sp);
  root.thenStmts = emitLoop(expEwk);
  std::vector<HirStmt> *elseSlot = &root.elseStmts;
  for (VcWireKind swk : wideningSourcesFor(expEwk)) {
    HirStmt br; br.kind = "if"; br.span = sp;
    br.cond = mkBin("===", "bool", mkLocal(ewkVar, "u32", sp), mkU32(static_cast<uint32_t>(swk), sp), sp);
    br.thenStmts = emitLoop(swk);
    elseSlot->push_back(std::move(br));
    elseSlot = &elseSlot->back().elseStmts;
  }
  elseSlot->push_back(mkTrapBounds(sp));
  out.push_back(std::move(root));
}

void VcLowerer::emitCheckExactLen(std::vector<HirStmt> &out, const std::string &flenVar,
                                  VcWireKind wk, const HirSpan &sp) {
  uint32_t w = scalarWireWidth(wk);
  if (w == 0) return;
  HirStmt chk; chk.kind = "if"; chk.span = sp;
  chk.cond = mkBin("!==", "bool", mkLocal(flenVar, "u32", sp), mkU32(w, sp), sp);
  chk.thenStmts.push_back(mkTrapBounds(sp));
  out.push_back(std::move(chk));
}

void VcLowerer::emitDecodeStructBody(std::vector<HirStmt> &body, const HirTypeDecl &td,
                                     llvm::StringRef skipField, const HirSpan &sp) {
  std::vector<const HirField *> fields;
  std::map<uint32_t, std::string> seenHashes;
  for (const auto &f : td.fields) {
    if (f.isStatic || (!skipField.empty() && f.name == skipField)) continue;
    auto [it, ok] = seenHashes.emplace(fnv1a32(f.name), f.name);
    if (!ok) {
      addVcDiag(diags, "r03-codec-hash-collision", "VersionedCodec field hash collision between '" + it->second + "' and '" + f.name + "'", sp);
      return;
    }
    fields.push_back(&f);
  }
  std::set<std::string> visiting;
  uint64_t expectedHash = computeTypeSchemaHash(td, skipField, visiting, sp);
  const uint32_t expectedCount = static_cast<uint32_t>(fields.size());

  auto initObj = std::make_unique<HirExpr>(); initObj->kind = "object_lit"; initObj->type = td.id; initObj->span = sp;
  for (const auto &f : td.fields) {
    if (f.isStatic) continue;
    if (!skipField.empty() && f.name == skipField) {
      std::set<std::string> vs; initObj->props.push_back({f.name, mkVcDefaultValue(f.type, prog, sp, vs), false});
    } else initObj->props.push_back({f.name, mkVcFieldDefault(f, prog, sp), false});
  }
  body.push_back(mkVar("out", td.id, true, std::move(initObj), sp));
  body.push_back(mkVar("m0", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  body.push_back(mkVar("m1", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  body.push_back(mkVar("ver", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  body.push_back(mkVar("fc", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  body.push_back(mkVar("sh", "u64", false, mkByteOp("readU64LE", "u64", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  {
    HirStmt hdr; hdr.kind = "if"; hdr.span = sp;
    hdr.cond = mkBin("||", "bool", mkBin("!==", "bool", mkLocal("m0", "u32", sp), mkU32(kVcMagic0, sp), sp),
                     mkBin("||", "bool", mkBin("!==", "bool", mkLocal("m1", "u32", sp), mkU32(kVcMagic1, sp), sp),
                           mkBin("!==", "bool", mkLocal("ver", "u32", sp), mkU32(kVcFormatVersion, sp), sp), sp), sp);
    hdr.thenStmts.push_back(mkTrapBounds(sp)); body.push_back(std::move(hdr));
  }
  {
    HirStmt fcChk; fcChk.kind = "if"; fcChk.span = sp;
    fcChk.cond = mkBin(">", "bool", mkLocal("fc", "u32", sp),
                       mkBin("/", "u32", mkByteOp("remaining", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkU32(12, sp), sp), sp);
    fcChk.thenStmts.push_back(mkTrapBounds(sp)); body.push_back(std::move(fcChk));
  }

  HirStmt fastIf; fastIf.kind = "if"; fastIf.span = sp;
  fastIf.cond = mkBin("&&", "bool", mkBin("===", "bool", mkLocal("sh", "u64", sp), mkU64(expectedHash, sp), sp),
                      mkBin("===", "bool", mkLocal("fc", "u32", sp), mkU32(expectedCount, sp), sp), sp);
  for (const HirField *f : fields) {
    std::string logTy = fieldLogicalType(td, *f);
    VcWireKind wk = classifyWireKind(logTy, f->type);
    std::string vFid = fresh("__vc_ff"), vWk = fresh("__vc_fw"), vLen = fresh("__vc_fl"), vPs = fresh("__vc_fps"), vEnd = fresh("__vc_fend");
    fastIf.thenStmts.push_back(mkVar(vFid, "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    fastIf.thenStmts.push_back(mkVar(vWk, "u32", false, mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); fastIf.thenStmts.push_back(std::move(d)); }
    { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); fastIf.thenStmts.push_back(std::move(d)); }
    fastIf.thenStmts.push_back(mkVar(vLen, "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    HirStmt bad; bad.kind = "if"; bad.span = sp;
    bad.cond = mkBin("||", "bool", mkBin("!==", "bool", mkLocal(vFid, "u32", sp), mkU32(fnv1a32(f->name), sp), sp),
                     mkBin("||", "bool", mkBin("!==", "bool", mkLocal(vWk, "u32", sp), mkU32(static_cast<uint32_t>(wk), sp), sp),
                           mkBin(">", "bool", mkLocal(vLen, "u32", sp), mkByteOp("remaining", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp), sp), sp);
    bad.thenStmts.push_back(mkTrapBounds(sp)); fastIf.thenStmts.push_back(std::move(bad));
    emitCheckExactLen(fastIf.thenStmts, vLen, wk, sp);
    fastIf.thenStmts.push_back(mkVar(vPs, "u32", false, mkByteOp("offset", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    fastIf.thenStmts.push_back(mkVar(vEnd, "u32", false, mkBin("+", "u32", mkLocal(vPs, "u32", sp), mkLocal(vLen, "u32", sp), sp), sp));
    auto val = emitDecodePayloadWithWireKind(fastIf.thenStmts, wk, logTy, f->type, vEnd, sp);
    fastIf.thenStmts.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f->name, f->index, f->type, std::move(val), sp));
    HirStmt endChk; endChk.kind = "if"; endChk.span = sp;
    endChk.cond = mkBin("!==", "bool", mkByteOp("offset", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkLocal(vEnd, "u32", sp), sp);
    endChk.thenStmts.push_back(mkTrapBounds(sp)); fastIf.thenStmts.push_back(std::move(endChk));
  }

  std::string vIdx = fresh("__vc_idx");
  fastIf.elseStmts.push_back(mkVar(vIdx, "u32", true, mkU32(0, sp), sp));
  HirStmt lp; lp.kind = "while"; lp.span = sp;
  lp.cond = mkBin("<", "bool", mkLocal(vIdx, "u32", sp), mkLocal("fc", "u32", sp), sp);
  auto &lb = lp.body;
  lb.push_back(mkVar("wfid", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  lb.push_back(mkVar("wwk", "u32", false, mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU8", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); lb.push_back(std::move(d)); }
  { HirStmt d; d.kind = "expr"; d.span = sp; d.expr = mkByteOp("readU16LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp); lb.push_back(std::move(d)); }
  lb.push_back(mkVar("wlen", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  {
    HirStmt ov; ov.kind = "if"; ov.span = sp;
    ov.cond = mkBin(">", "bool", mkLocal("wlen", "u32", sp), mkByteOp("remaining", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
    ov.thenStmts.push_back(mkTrapBounds(sp)); lb.push_back(std::move(ov));
  }
  lb.push_back(mkVar("wps", "u32", false, mkByteOp("offset", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
  lb.push_back(mkVar("wnext", "u32", false, mkBin("+", "u32", mkLocal("wps", "u32", sp), mkLocal("wlen", "u32", sp), sp), sp));

  std::vector<HirStmt> *dispatchSlot = &lb;
  for (const HirField *f : fields) {
    std::string logTy = fieldLogicalType(td, *f);
    VcWireKind dstWk = classifyWireKind(logTy, f->type);
    HirStmt br; br.kind = "if"; br.span = sp;
    br.cond = mkBin("===", "bool", mkLocal("wfid", "u32", sp), mkU32(fnv1a32(f->name), sp), sp);
    auto emitArm = [&](VcWireKind srcWk) -> std::vector<HirStmt> {
      std::vector<HirStmt> st;
      emitCheckExactLen(st, "wlen", srcWk, sp);
      auto val = emitDecodePayloadWithWireKind(st, srcWk, logTy, f->type, "wnext", sp);
      st.push_back(mkPropSet(mkLocal("out", td.id, sp), td.id, f->name, f->index, f->type, std::move(val), sp));
      HirStmt ec; ec.kind = "if"; ec.span = sp;
      ec.cond = mkBin("!==", "bool", mkByteOp("offset", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkLocal("wnext", "u32", sp), sp);
      ec.thenStmts.push_back(mkTrapBounds(sp)); st.push_back(std::move(ec));
      return st;
    };
    HirStmt wkIf; wkIf.kind = "if"; wkIf.span = sp;
    wkIf.cond = mkBin("===", "bool", mkLocal("wwk", "u32", sp), mkU32(static_cast<uint32_t>(dstWk), sp), sp);
    wkIf.thenStmts = emitArm(dstWk);
    std::vector<HirStmt> *wkElse = &wkIf.elseStmts;
    for (VcWireKind swk : wideningSourcesFor(dstWk)) {
      HirStmt wbr; wbr.kind = "if"; wbr.span = sp;
      wbr.cond = mkBin("===", "bool", mkLocal("wwk", "u32", sp), mkU32(static_cast<uint32_t>(swk), sp), sp);
      wbr.thenStmts = emitArm(swk);
      wkElse->push_back(std::move(wbr));
      wkElse = &wkElse->back().elseStmts;
    }
    wkElse->push_back(mkTrapBounds(sp));
    br.thenStmts.push_back(std::move(wkIf));
    dispatchSlot->push_back(std::move(br));
    dispatchSlot = &dispatchSlot->back().elseStmts;
  }
  { HirStmt sk; sk.kind = "expr"; sk.span = sp; sk.expr = mkByteOp("seek", "void", mkLocal("r", "ByteReader", sp), mkLocal("wnext", "u32", sp), sp); dispatchSlot->push_back(std::move(sk)); }
  lb.push_back(mkAssign(vIdx, "u32", mkBin("+", "u32", mkLocal(vIdx, "u32", sp), mkU32(1, sp), sp), sp));
  fastIf.elseStmts.push_back(std::move(lp));
  body.push_back(std::move(fastIf));
  body.push_back(mkRet(mkLocal("out", td.id, sp), sp));
}

std::string VcLowerer::ensureDecodeFn(const HirTypeDecl &td, llvm::StringRef skipField, const HirSpan &sp) {
  std::string suffix = skipField.empty() ? "" : (":skip_" + sanitizeVcId(skipField));
  std::string fnId = "sc_vc_dec:" + sanitizeVcId(td.name) + suffix;
  if (!createdFns.insert(fnId).second) return fnId;
  HirFunction hf;
  hf.id = fnId;
  hf.name = "__vc_decode_" + sanitizeVcId(td.name) + (skipField.empty() ? "" : ("_skip_" + sanitizeVcId(skipField)));
  hf.kind = "function"; hf.returnType = td.id; hf.span = sp;
  hf.params.push_back({"r", "ByteReader", false, false, -1, nullptr});
  if (td.kind == "tagged_union") {
    hf.body.push_back(mkVar("vh", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    hf.body.push_back(mkVar("vtv", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    hf.body.push_back(mkVar("vlen", "u32", false, mkByteOp("readU32LE", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp));
    {
      HirStmt ov; ov.kind = "if"; ov.span = sp;
      ov.cond = mkBin(">", "bool", mkLocal("vlen", "u32", sp), mkByteOp("remaining", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), sp);
      ov.thenStmts.push_back(mkTrapBounds(sp)); hf.body.push_back(std::move(ov));
    }
    hf.body.push_back(mkVar("vend", "u32", false, mkBin("+", "u32", mkByteOp("offset", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkLocal("vlen", "u32", sp), sp), sp));
    std::vector<HirStmt> *slot = &hf.body;
    for (const auto &v : td.variants) {
      const HirTypeDecl *vtd = prog.findType(v.type);
      if (!vtd) continue;
      std::string subDec = ensureDecodeFn(*vtd, td.discriminantField, sp);
      HirStmt br; br.kind = "if"; br.span = sp;
      br.cond = mkBin("===", "bool", mkLocal("vh", "u32", sp), mkU32(fnv1a32(v.name), sp), sp);
      std::vector<std::unique_ptr<HirExpr>> ca; ca.push_back(mkLocal("r", "ByteReader", sp));
      br.thenStmts.push_back(mkVar("vp", vtd->id, false, mkCall(subDec, "__vc_vdec", vtd->id, std::move(ca), sp), sp));
      HirStmt ec; ec.kind = "if"; ec.span = sp;
      ec.cond = mkBin("!==", "bool", mkByteOp("offset", "u32", mkLocal("r", "ByteReader", sp), nullptr, sp), mkLocal("vend", "u32", sp), sp);
      ec.thenStmts.push_back(mkTrapBounds(sp)); br.thenStmts.push_back(std::move(ec));
      auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = vtd->id; obj->span = sp;
      for (const auto &f : vtd->fields) {
        if (f.isStatic) continue;
        if (f.name == td.discriminantField && td.discriminantField != "$tag") {
          obj->props.push_back({f.name, f.type == "string" ? mkStr(v.name, sp) : mkIntTy(f.type, v.tagValue, sp), false});
        } else {
          obj->props.push_back({f.name, mkPropGet(mkLocal("vp", vtd->id, sp), vtd->id, f.name, f.index, f.type, sp), false});
        }
      }
      br.thenStmts.push_back(mkRet(std::move(obj), sp));
      slot->push_back(std::move(br));
      slot = &slot->back().elseStmts;
    }
    slot->push_back(mkTrapBounds(sp));
  } else {
    emitDecodeStructBody(hf.body, td, skipField, sp);
  }
  synthFns.push_back(std::move(hf));
  return fnId;
}

} // namespace tsfg::unified::vci
