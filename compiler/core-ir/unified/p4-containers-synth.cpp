// SPDX-License-Identifier: MIT
// Wave P4-2 synthetic HIR helpers for SmallVec, FixedMap, FixedSet, BitSet (Path 1 & Path 2).
#include "p4-value-containers-internal.h"

namespace tsfg::unified::p4i {

std::string P4Lowerer::ensureHashHelper(llvm::StringRef keyTy, const HirSpan &sp) {
    std::string kt = normalizeKeyScalar(keyTy);
    std::string id = "p4:hash_" + sanitizeP4Id(kt);
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_hash_" + sanitizeP4Id(kt);
    hf.kind = "function"; hf.returnType = "u64"; hf.span = sp;
    hf.params.push_back({"k", kt, false, false, -1, nullptr});
    // Deterministic SplitMix64 matching `runtime/core/values.zig:hashU64`.
    hf.body.push_back(mkVar("x", "u64", true,
                            mkBin("^", "u64", mkKeyToU64(mkLocal("k", kt, sp), kt, sp),
                                  mkU64(0x9e3779b97f4a7c15ULL, sp), sp), sp));
    hf.body.push_back(mkAssign("x", "u64",
                               mkBin("*", "u64",
                                     mkBin("^", "u64", mkLocal("x", "u64", sp),
                                           mkBin(">>>", "u64", mkLocal("x", "u64", sp), mkU64(30, sp), sp), sp),
                                     mkU64(0xbf58476d1ce4e5b9ULL, sp), sp), sp));
    hf.body.push_back(mkAssign("x", "u64",
                               mkBin("*", "u64",
                                     mkBin("^", "u64", mkLocal("x", "u64", sp),
                                           mkBin(">>>", "u64", mkLocal("x", "u64", sp), mkU64(27, sp), sp), sp),
                                     mkU64(0x94d049bb133111ebULL, sp), sp), sp));
    hf.body.push_back(mkRet(mkBin("^", "u64", mkLocal("x", "u64", sp),
                                  mkBin(">>>", "u64", mkLocal("x", "u64", sp), mkU64(31, sp), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

std::string P4Lowerer::ensurePopcnt64(const HirSpan &sp) {
    const std::string id = "p4:popcnt64";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_popcnt64"; hf.kind = "function"; hf.returnType = "u32"; hf.span = sp;
    hf.params.push_back({"x", "u64", false, false, -1, nullptr});
    hf.body.push_back(mkVar("v", "u64", true,
                            mkBin("-", "u64", mkLocal("x", "u64", sp),
                                  mkBin("&", "u64", mkBin(">>>", "u64", mkLocal("x", "u64", sp), mkU64(1, sp), sp),
                                        mkU64(0x5555555555555555ULL, sp), sp), sp), sp));
    hf.body.push_back(mkAssign("v", "u64",
                               mkBin("+", "u64",
                                     mkBin("&", "u64", mkLocal("v", "u64", sp), mkU64(0x3333333333333333ULL, sp), sp),
                                     mkBin("&", "u64", mkBin(">>>", "u64", mkLocal("v", "u64", sp), mkU64(2, sp), sp),
                                           mkU64(0x3333333333333333ULL, sp), sp), sp), sp));
    hf.body.push_back(mkAssign("v", "u64",
                               mkBin("&", "u64",
                                     mkBin("+", "u64", mkLocal("v", "u64", sp),
                                           mkBin(">>>", "u64", mkLocal("v", "u64", sp), mkU64(4, sp), sp), sp),
                                     mkU64(0x0f0f0f0f0f0f0f0fULL, sp), sp), sp));
    hf.body.push_back(mkRet(mkConv("u32", "wrap",
                                   mkBin(">>>", "u64",
                                         mkBin("*", "u64", mkLocal("v", "u64", sp), mkU64(0x0101010101010101ULL, sp), sp),
                                         mkU64(56, sp), sp), sp), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

std::string P4Lowerer::ensureCtz64(const HirSpan &sp) {
    const std::string id = "p4:ctz64";
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_ctz64"; hf.kind = "function"; hf.returnType = "u32"; hf.span = sp;
    hf.params.push_back({"x", "u64", false, false, -1, nullptr});
    auto mkClz32 = [&](std::unique_ptr<HirExpr> arg) {
      auto e = std::make_unique<HirExpr>();
      e->kind = "math_op"; e->op = "clz32"; e->name = "clz32"; e->type = "i32";
      e->args.push_back(std::move(arg)); e->span = sp;
      return e;
    };
    auto lowBranch = [&](const std::string &wName, uint32_t bias) {
      auto iso = mkBin("&", "u32", mkLocal(wName, "u32", sp),
                       mkBin("-", "u32", mkU32(0, sp), mkLocal(wName, "u32", sp), sp), sp);
      auto c = mkBin("-", "i32", mkI32(31, sp), mkClz32(std::move(iso)), sp);
      return mkRet(mkBin("+", "u32", mkU32(bias, sp), mkConv("u32", "wrap", std::move(c), sp), sp), sp);
    };
    hf.body.push_back(mkVar("lo", "u32", false, mkConv("u32", "wrap", mkLocal("x", "u64", sp), sp), sp));
    hf.body.push_back(mkIf(mkBin("!==", "bool", mkLocal("lo", "u32", sp), mkU32(0, sp), sp),
                           mkStmt1(lowBranch("lo", 0)), {}, sp));
    hf.body.push_back(mkVar("hi", "u32", false,
                            mkConv("u32", "wrap", mkBin(">>>", "u64", mkLocal("x", "u64", sp), mkU64(32, sp), sp), sp), sp));
    hf.body.push_back(lowBranch("hi", 32));
    helpers.push_back(std::move(hf));
    return id;
  }

const P4ContainerInfo *P4Lowerer::ensureContainerType(llvm::StringRef rawType, const HirSpan &sp) {
    std::string clean = stripNullish(rawType);
    auto it = containers.find(clean);
    if (it != containers.end()) return &it->second;

    std::string kind;
    std::vector<std::string> args;
    int64_t cap = 0;
    bool validCap = false;
    if (!parseP4ContainerType(clean, kind, args, cap, validCap)) return nullptr;

    if (!validCap || cap < static_cast<int64_t>(kP4ContainerMinCap) ||
        cap > static_cast<int64_t>(kP4ContainerMaxCap)) {
      addP4Diag(diags, "r01-d-integer-range", "r01-types",
                kind + " capacity/size must be an integer in 1..65536 (got '" + clean + "')", sp);
      return nullptr;
    }

    P4ContainerInfo ci;
    ci.rawType = clean;
    ci.kind = kind;
    ci.cap = static_cast<uint32_t>(cap);
    std::string key = sanitizeP4Id(clean);

    if (kind == "SmallVec") {
      ci.elemOrKey = args[0];
      uint32_t sz = 0, al = 1, lf = 0;
      if (!computeValueTypeMetrics(ci.elemOrKey, prog, sz, al, lf)) {
        addP4Diag(diags, "r01-value-nonvalue", "r01-values",
                  "SmallVec element type '" + ci.elemOrKey + "' must be a pure value type with zero managed refs", sp);
        return nullptr;
      }
      std::set<std::string> visiting;
      (void)collectLeafDescs(ci.elemOrKey, prog, "", ci.valLeaves, visiting);
      ci.synthTypeName = "__P4_SV_" + key;
      ci.synthTypeId = "p4:" + ci.synthTypeName;
      HirTypeDecl td;
      td.id = ci.synthTypeId; td.name = ci.synthTypeName; td.kind = "component";
      td.numericTypeId = ++nextTypeId; td.span = sp;
      td.fields.push_back({"data", "FixedArray<" + ci.elemOrKey + "," + std::to_string(ci.cap) + ">", 0, false, false, false, nullptr});
      td.fields.push_back({"len", "u32", 1, false, false, false, nullptr});
      prog.types.push_back(std::move(td));
    } else if (kind == "FixedMap") {
      ci.elemOrKey = args[0];
      ci.valTy = args[1];
      if (!isValidP4MapKeyType(ci.elemOrKey)) {
        addP4Diag(diags, "r01-value-nonvalue", "r01-values",
                  "FixedMap key type '" + ci.elemOrKey + "' must be a fixed-width scalar or Handle<T>", sp);
        return nullptr;
      }
      uint32_t sz = 0, al = 1, lf = 0;
      if (!computeValueTypeMetrics(ci.valTy, prog, sz, al, lf)) {
        addP4Diag(diags, "r01-value-nonvalue", "r01-values",
                  "FixedMap value type '" + ci.valTy + "' must be a pure value type with zero managed refs", sp);
        return nullptr;
      }
      std::set<std::string> visiting;
      (void)collectLeafDescs(ci.valTy, prog, "", ci.valLeaves, visiting);
      ci.synthTypeName = "__P4_FM_" + key;
      ci.synthTypeId = "p4:" + ci.synthTypeName;
      HirTypeDecl td;
      td.id = ci.synthTypeId; td.name = ci.synthTypeName; td.kind = "component";
      td.numericTypeId = ++nextTypeId; td.span = sp;
      td.fields.push_back({"keys", "FixedArray<" + ci.elemOrKey + "," + std::to_string(ci.cap) + ">", 0, false, false, false, nullptr});
      td.fields.push_back({"vals", "FixedArray<" + ci.valTy + "," + std::to_string(ci.cap) + ">", 1, false, false, false, nullptr});
      td.fields.push_back({"states", "FixedArray<u8," + std::to_string(ci.cap) + ">", 2, false, false, false, nullptr});
      td.fields.push_back({"size", "u32", 3, false, false, false, nullptr});
      prog.types.push_back(std::move(td));
    } else if (kind == "FixedSet") {
      ci.elemOrKey = args[0];
      if (!isValidP4MapKeyType(ci.elemOrKey)) {
        addP4Diag(diags, "r01-value-nonvalue", "r01-values",
                  "FixedSet key type '" + ci.elemOrKey + "' must be a fixed-width scalar or Handle<T>", sp);
        return nullptr;
      }
      ci.synthTypeName = "__P4_FS_" + key;
      ci.synthTypeId = "p4:" + ci.synthTypeName;
      HirTypeDecl td;
      td.id = ci.synthTypeId; td.name = ci.synthTypeName; td.kind = "component";
      td.numericTypeId = ++nextTypeId; td.span = sp;
      td.fields.push_back({"keys", "FixedArray<" + ci.elemOrKey + "," + std::to_string(ci.cap) + ">", 0, false, false, false, nullptr});
      td.fields.push_back({"states", "FixedArray<u8," + std::to_string(ci.cap) + ">", 1, false, false, false, nullptr});
      td.fields.push_back({"size", "u32", 2, false, false, false, nullptr});
      prog.types.push_back(std::move(td));
    } else { // BitSet
      ci.wordCount = (ci.cap + 63u) / 64u;
      ci.synthTypeName = "__P4_BS_" + std::to_string(ci.cap);
      ci.synthTypeId = "p4:" + ci.synthTypeName;
      HirTypeDecl td;
      td.id = ci.synthTypeId; td.name = ci.synthTypeName; td.kind = "component";
      td.numericTypeId = ++nextTypeId; td.span = sp;
      td.fields.push_back({"words", "FixedArray<u64," + std::to_string(ci.wordCount) + ">", 0, false, false, false, nullptr});
      prog.types.push_back(std::move(td));
    }
    prog.buildIndexes();
    auto [ins, ok] = containers.emplace(clean, std::move(ci));
    (void)ok;
    return &ins->second;
  }

std::unique_ptr<HirExpr> P4Lowerer::mkZeroArrayLoop(const std::string &elemTy, uint32_t count, const std::string &idKey, const HirSpan &sp) {
    std::string fnId = "p4:zarr_" + idKey;
    std::string arrTy = "Array<" + elemTy + ">";
    if (createdHelpers.insert(fnId).second) {
      HirFunction hf;
      hf.id = fnId; hf.name = "__tsfg_p4_zarr_" + idKey; hf.kind = "function";
      hf.returnType = "FixedArray<" + elemTy + "," + std::to_string(count) + ">"; hf.span = sp;
      auto empty = std::make_unique<HirExpr>(); empty->kind = "array_lit"; empty->type = arrTy; empty->span = sp;
      hf.body.push_back(mkVar("a", arrTy, false, std::move(empty), sp));
      hf.body.push_back(mkVar("i", "u32", true, mkU32(0, sp), sp));
      std::vector<HirStmt> lb;
      auto push = std::make_unique<HirExpr>(); push->kind = "arr_op"; push->op = "push"; push->type = "u32";
      push->receiver = mkLocal("a", arrTy, sp); push->args.push_back(mkDefaultScalarOrValue(elemTy, prog, sp)); push->span = sp;
      lb.push_back(mkExprStmt(std::move(push), sp));
      lb.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(1, sp), sp), sp));
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("i", "u32", sp), mkU32(count, sp), sp), std::move(lb), sp));
      hf.body.push_back(mkRet(mkLocal("a", hf.returnType, sp), sp));
      helpers.push_back(std::move(hf));
    }
    return mkCall(fnId, "__tsfg_p4_zarr_" + idKey, "FixedArray<" + elemTy + "," + std::to_string(count) + ">", {}, sp);
  }

  // Canonical Path 1 constructor helper (`__P4_*` struct backed by `FixedArray`).
std::string P4Lowerer::ensureStructNewHelper(const P4ContainerInfo &ci, const HirSpan &sp) {
    std::string id = "p4:new_" + ci.synthTypeName;
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_new_" + ci.synthTypeName; hf.kind = "function";
    hf.returnType = ci.synthTypeId; hf.span = sp;
    auto obj = std::make_unique<HirExpr>(); obj->kind = "object_lit"; obj->type = ci.synthTypeId; obj->span = sp;
    std::string k = sanitizeP4Id(ci.synthTypeName);
    if (ci.kind == "SmallVec") {
      obj->props.push_back({"data", mkZeroArrayLoop(ci.elemOrKey, ci.cap, k + "_d", sp), false});
      obj->props.push_back({"len", mkU32(0, sp), false});
    } else if (ci.kind == "FixedMap") {
      obj->props.push_back({"keys", mkZeroArrayLoop(ci.elemOrKey, ci.cap, k + "_k", sp), false});
      obj->props.push_back({"vals", mkZeroArrayLoop(ci.valTy, ci.cap, k + "_v", sp), false});
      obj->props.push_back({"states", mkZeroArrayLoop("u8", ci.cap, k + "_s", sp), false});
      obj->props.push_back({"size", mkU32(0, sp), false});
    } else if (ci.kind == "FixedSet") {
      obj->props.push_back({"keys", mkZeroArrayLoop(ci.elemOrKey, ci.cap, k + "_k", sp), false});
      obj->props.push_back({"states", mkZeroArrayLoop("u8", ci.cap, k + "_s", sp), false});
      obj->props.push_back({"size", mkU32(0, sp), false});
    } else {
      obj->props.push_back({"words", mkZeroArrayLoop("u64", ci.wordCount, k + "_w", sp), false});
    }
    hf.body.push_back(mkRet(std::move(obj), sp));
    helpers.push_back(std::move(hf));
    return id;
  }

  // Shared linear-probe backward-shift delete body (works on BOTH `ScratchSpan` and `FixedArray`!).
void P4Lowerer::appendBackwardShiftDelete(std::vector<HirStmt> &body, llvm::StringRef keyTy, uint32_t cap,
                                 const SlotArrayRef &statesRef,
                                 const SlotArrayRef &keysRef,
                                 const std::vector<SlotArrayRef> &valRefs,
                                 const std::string &hashId, const HirSpan &sp) {
    auto slotMod = [&](std::unique_ptr<HirExpr> x) {
      return mkBin("%", "u32", std::move(x), mkU32(cap, sp), sp);
    };
    auto dist = [&](std::unique_ptr<HirExpr> from, std::unique_ptr<HirExpr> to) {
      return slotMod(mkBin("-", "u32", mkBin("+", "u32", std::move(to), mkU32(cap, sp), sp), std::move(from), sp));
    };
    body.push_back(mkVar("hole", "u32", true, mkLocal("p", "u32", sp), sp));
    body.push_back(mkVar("scan", "u32", true, slotMod(mkBin("+", "u32", mkLocal("hole", "u32", sp), mkU32(1, sp), sp)), sp));
    std::vector<HirStmt> lb;
    lb.push_back(mkVar("ideal", "u32", false,
                       mkConv("u32", "wrap",
                              mkBin("%", "u64",
                                    mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkElemGet(keysRef.load(sp), mkLocal("scan", "u32", sp), keyTy.str(), sp)), sp),
                                    mkU64(cap, sp), sp), sp), sp));
    std::vector<HirStmt> mv;
    mv.push_back(mkExprStmt(mkElemSet(keysRef.load(sp), mkLocal("hole", "u32", sp),
                                      mkElemGet(keysRef.load(sp), mkLocal("scan", "u32", sp), keyTy.str(), sp), keyTy.str(), sp), sp));
    for (const auto &vr : valRefs) {
      const std::string &vty = vr.type;
      std::string elemTy = (vty.rfind("ScratchSpan<", 0) == 0) ? unwrapGenericArg(vty, "ScratchSpan<")
                                                               : unwrapGenericArg(vty, "FixedArray<");
      if (vty.rfind("FixedArray<", 0) == 0) { uint32_t dummy = 0; parseFixedArrayType(vty, elemTy, dummy); }
      mv.push_back(mkExprStmt(mkElemSet(vr.load(sp), mkLocal("hole", "u32", sp),
                                        mkElemGet(vr.load(sp), mkLocal("scan", "u32", sp), elemTy, sp), elemTy, sp), sp));
    }
    mv.push_back(mkAssign("hole", "u32", mkLocal("scan", "u32", sp), sp));
    lb.push_back(mkIf(mkBin("<", "bool",
                            dist(mkLocal("ideal", "u32", sp), mkLocal("hole", "u32", sp)),
                            dist(mkLocal("ideal", "u32", sp), mkLocal("scan", "u32", sp)), sp),
                      std::move(mv), {}, sp));
    lb.push_back(mkAssign("scan", "u32", slotMod(mkBin("+", "u32", mkLocal("scan", "u32", sp), mkU32(1, sp), sp)), sp));
    body.push_back(mkWhile(mkBin("===", "bool",
                                 mkElemGet(statesRef.load(sp), mkLocal("scan", "u32", sp), "u8", sp),
                                 mkInt("u8", 1, sp), sp),
                           std::move(lb), sp));
    body.push_back(mkExprStmt(mkElemSet(statesRef.load(sp), mkLocal("hole", "u32", sp), mkInt("u8", 0, sp), "u8", sp), sp));
  }

  // Synthesize Path 1 canonical struct method helper.
std::string P4Lowerer::ensureStructMethod(const P4ContainerInfo &ci, llvm::StringRef op, const HirSpan &sp) {
    std::string id = "p4:m_" + ci.synthTypeName + "_" + op.str();
    if (!createdHelpers.insert(id).second) return id;
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_" + ci.synthTypeName + "_" + op.str();
    hf.kind = "function"; hf.span = sp;
    hf.params.push_back({"c", ci.synthTypeId, false, false, -1, nullptr});

    const std::string cCap = std::to_string(ci.cap);
    if (ci.kind == "SmallVec") {
      const std::string dataTy = "FixedArray<" + ci.elemOrKey + "," + cCap + ">";
      auto getData = [&]() { return mkPropGet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "data", 0, dataTy, sp); };
      auto getLen = [&]() { return mkPropGet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "len", 1, "u32", sp); };
      if (op == "push") {
        hf.returnType = "void"; hf.params.push_back({"v", ci.elemOrKey, false, false, -1, nullptr});
        hf.body.push_back(mkVar("n", "u32", false, getLen(), sp));
        hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("n", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
        hf.body.push_back(mkExprStmt(mkElemSet(getData(), mkLocal("n", "u32", sp), mkLocal("v", ci.elemOrKey, sp), ci.elemOrKey, sp), sp));
        hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "len", 1, "u32",
                                               mkBin("+", "u32", mkLocal("n", "u32", sp), mkU32(1, sp), sp), sp), sp));
      } else if (op == "pop") {
        hf.returnType = ci.elemOrKey;
        hf.body.push_back(mkVar("n", "u32", false, getLen(), sp));
        hf.body.push_back(mkIf(mkBin("===", "bool", mkLocal("n", "u32", sp), mkU32(0, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
        hf.body.push_back(mkVar("idx", "u32", false, mkBin("-", "u32", mkLocal("n", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "len", 1, "u32", mkLocal("idx", "u32", sp), sp), sp));
        hf.body.push_back(mkRet(mkElemGet(getData(), mkLocal("idx", "u32", sp), ci.elemOrKey, sp), sp));
      } else if (op == "get") {
        hf.returnType = ci.elemOrKey; hf.params.push_back({"i", "u32", false, false, -1, nullptr});
        hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("i", "u32", sp), getLen(), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
        hf.body.push_back(mkRet(mkElemGet(getData(), mkLocal("i", "u32", sp), ci.elemOrKey, sp), sp));
      } else if (op == "set") {
        hf.returnType = "void"; hf.params.push_back({"i", "u32", false, false, -1, nullptr});
        hf.params.push_back({"v", ci.elemOrKey, false, false, -1, nullptr});
        hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("i", "u32", sp), getLen(), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
        hf.body.push_back(mkExprStmt(mkElemSet(getData(), mkLocal("i", "u32", sp), mkLocal("v", ci.elemOrKey, sp), ci.elemOrKey, sp), sp));
      } else if (op == "clear") {
        hf.returnType = "void";
        hf.body.push_back(mkExprStmt(mkPropSet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "len", 1, "u32", mkU32(0, sp), sp), sp));
      } else if (op == "readSpan") {
        hf.returnType = "ReadSpan<" + ci.elemOrKey + ">";
        auto spE = std::make_unique<HirExpr>(); spE->kind = "read_span"; spE->type = hf.returnType;
        spE->receiver = getData(); spE->args.push_back(mkU32(0, sp)); spE->args.push_back(getLen()); spE->span = sp;
        hf.body.push_back(mkRet(std::move(spE), sp));
      }
    } else if (ci.kind == "FixedMap" || ci.kind == "FixedSet") {
      const bool isMap = (ci.kind == "FixedMap");
      const std::string keysTy = "FixedArray<" + ci.elemOrKey + "," + cCap + ">";
      const std::string statesTy = "FixedArray<u8," + cCap + ">";
      const std::string valsTy = isMap ? "FixedArray<" + ci.valTy + "," + cCap + ">" : "";
      const int32_t stIdx = isMap ? 2 : 1;
      const int32_t szIdx = isMap ? 3 : 2;
      const std::string hashId = ensureHashHelper(ci.elemOrKey, sp);
      auto getSt = [&]() { return mkPropGet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "states", stIdx, statesTy, sp); };
      auto getKs = [&]() { return mkPropGet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "keys", 0, keysTy, sp); };
      auto getVs = [&]() { return mkPropGet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "vals", 1, valsTy, sp); };
      auto getSz = [&]() { return mkPropGet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "size", szIdx, "u32", sp); };
      auto setSz = [&](std::unique_ptr<HirExpr> v) {
        return mkExprStmt(mkPropSet(mkLocal("c", ci.synthTypeId, sp), ci.synthTypeId, "size", szIdx, "u32", std::move(v), sp), sp);
      };
      if (op == "set" || op == "add") {
        hf.returnType = isMap ? "void" : "bool";
        hf.params.push_back({"k", ci.elemOrKey, false, false, -1, nullptr});
        if (isMap) hf.params.push_back({"v", ci.valTy, false, false, -1, nullptr});
        hf.body.push_back(mkVar("p", "u32", true,
                                mkConv("u32", "wrap", mkBin("%", "u64",
                                                            mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkLocal("k", ci.elemOrKey, sp)), sp),
                                                            mkU64(ci.cap, sp), sp), sp), sp));
        hf.body.push_back(mkVar("steps", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkVar("st", "u8", false, mkElemGet(getSt(), mkLocal("p", "u32", sp), "u8", sp), sp));
        std::vector<HirStmt> insB;
        insB.push_back(mkExprStmt(mkElemSet(getSt(), mkLocal("p", "u32", sp), mkInt("u8", 1, sp), "u8", sp), sp));
        insB.push_back(mkExprStmt(mkElemSet(getKs(), mkLocal("p", "u32", sp), mkLocal("k", ci.elemOrKey, sp), ci.elemOrKey, sp), sp));
        if (isMap) insB.push_back(mkExprStmt(mkElemSet(getVs(), mkLocal("p", "u32", sp), mkLocal("v", ci.valTy, sp), ci.valTy, sp), sp));
        insB.push_back(setSz(mkBin("+", "u32", getSz(), mkU32(1, sp), sp)));
        if (isMap) insB.push_back(mkRet(mkUndef("void", sp), sp));
        else insB.push_back(mkRet(mkBool(true, sp), sp));
        lb.push_back(mkIf(mkBin("===", "bool", mkLocal("st", "u8", sp), mkInt("u8", 0, sp), sp), std::move(insB), {}, sp));
        std::vector<HirStmt> hitB;
        if (isMap) {
          hitB.push_back(mkExprStmt(mkElemSet(getVs(), mkLocal("p", "u32", sp), mkLocal("v", ci.valTy, sp), ci.valTy, sp), sp));
          hitB.push_back(mkRet(mkUndef("void", sp), sp));
        } else {
          hitB.push_back(mkRet(mkBool(false, sp), sp));
        }
        lb.push_back(mkIf(mkKeyEq(mkElemGet(getKs(), mkLocal("p", "u32", sp), ci.elemOrKey, sp),
                                  mkLocal("k", ci.elemOrKey, sp), ci.elemOrKey, sp), std::move(hitB), {}, sp));
        lb.push_back(mkAssign("p", "u32", mkBin("%", "u32", mkBin("+", "u32", mkLocal("p", "u32", sp), mkU32(1, sp), sp), mkU32(ci.cap, sp), sp), sp));
        lb.push_back(mkAssign("steps", "u32", mkBin("+", "u32", mkLocal("steps", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("steps", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
        hf.body.push_back(mkTrapBounds(sp));
        if (!isMap) hf.body.push_back(mkRet(mkBool(false, sp), sp));
      } else if (op == "get" || op == "has") {
        const bool isGet = (op == "get");
        hf.returnType = isGet ? (ci.valTy + "|undefined") : "bool";
        hf.params.push_back({"k", ci.elemOrKey, false, false, -1, nullptr});
        hf.body.push_back(mkVar("p", "u32", true,
                                mkConv("u32", "wrap", mkBin("%", "u64",
                                                            mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkLocal("k", ci.elemOrKey, sp)), sp),
                                                            mkU64(ci.cap, sp), sp), sp), sp));
        hf.body.push_back(mkVar("steps", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkIf(mkBin("===", "bool", mkElemGet(getSt(), mkLocal("p", "u32", sp), "u8", sp), mkInt("u8", 0, sp), sp), mkStmt1(mkRet(isGet ? mkUndef(hf.returnType, sp) : mkBool(false, sp), sp)), {}, sp));
        lb.push_back(mkIf(mkKeyEq(mkElemGet(getKs(), mkLocal("p", "u32", sp), ci.elemOrKey, sp),
                                  mkLocal("k", ci.elemOrKey, sp), ci.elemOrKey, sp), mkStmt1(mkRet(isGet ? mkElemGet(getVs(), mkLocal("p", "u32", sp), ci.valTy, sp) : mkBool(true, sp), sp)), {}, sp));
        lb.push_back(mkAssign("p", "u32", mkBin("%", "u32", mkBin("+", "u32", mkLocal("p", "u32", sp), mkU32(1, sp), sp), mkU32(ci.cap, sp), sp), sp));
        lb.push_back(mkAssign("steps", "u32", mkBin("+", "u32", mkLocal("steps", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("steps", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
        hf.body.push_back(mkRet(isGet ? mkUndef(hf.returnType, sp) : mkBool(false, sp), sp));
      } else if (op == "delete") {
        hf.returnType = "bool"; hf.params.push_back({"k", ci.elemOrKey, false, false, -1, nullptr});
        // Read fields directly via SlotArrayRef so value-types-lower does NOT clone backing FixedArrays.
        SlotArrayRef stRef{"c", statesTy, ci.synthTypeId, "states", stIdx};
        SlotArrayRef kRef{"c", keysTy, ci.synthTypeId, "keys", 0};
        std::vector<SlotArrayRef> vRefs;
        if (isMap) vRefs.push_back({"c", valsTy, ci.synthTypeId, "vals", 1});
        hf.body.push_back(mkVar("p", "u32", true,
                                mkConv("u32", "wrap", mkBin("%", "u64",
                                                            mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkLocal("k", ci.elemOrKey, sp)), sp),
                                                            mkU64(ci.cap, sp), sp), sp), sp));
        hf.body.push_back(mkVar("steps", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkIf(mkBin("===", "bool", mkElemGet(getSt(), mkLocal("p", "u32", sp), "u8", sp), mkInt("u8", 0, sp), sp), mkStmt1(mkRet(mkBool(false, sp), sp)), {}, sp));
        std::vector<HirStmt> foundB;
        appendBackwardShiftDelete(foundB, ci.elemOrKey, ci.cap, stRef, kRef, vRefs, hashId, sp);
        foundB.push_back(setSz(mkBin("-", "u32", getSz(), mkU32(1, sp), sp)));
        foundB.push_back(mkRet(mkBool(true, sp), sp));
        lb.push_back(mkIf(mkKeyEq(mkElemGet(getKs(), mkLocal("p", "u32", sp), ci.elemOrKey, sp),
                                  mkLocal("k", ci.elemOrKey, sp), ci.elemOrKey, sp), std::move(foundB), {}, sp));
        lb.push_back(mkAssign("p", "u32", mkBin("%", "u32", mkBin("+", "u32", mkLocal("p", "u32", sp), mkU32(1, sp), sp), mkU32(ci.cap, sp), sp), sp));
        lb.push_back(mkAssign("steps", "u32", mkBin("+", "u32", mkLocal("steps", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("steps", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
        hf.body.push_back(mkRet(mkBool(false, sp), sp));
      } else if (op == "clear") {
        hf.returnType = "void";
        hf.body.push_back(mkVar("i", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkExprStmt(mkElemSet(getSt(), mkLocal("i", "u32", sp), mkInt("u8", 0, sp), "u8", sp), sp));
        lb.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("i", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
        hf.body.push_back(setSz(mkU32(0, sp)));
      } else if (op == "key_at" || op == "value_at") {
        const bool isKey = (op == "key_at");
        std::string elTy = isKey ? ci.elemOrKey : ci.valTy;
        hf.returnType = elTy + "|undefined";
        hf.params.push_back({"slot", "u32", false, false, -1, nullptr});
        hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("slot", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
        hf.body.push_back(mkIf(mkBin("!==", "bool", mkElemGet(getSt(), mkLocal("slot", "u32", sp), "u8", sp), mkInt("u8", 1, sp), sp), mkStmt1(mkRet(mkUndef(hf.returnType, sp), sp)), {}, sp));
        hf.body.push_back(mkRet(mkElemGet(isKey ? getKs() : getVs(), mkLocal("slot", "u32", sp), elTy, sp), sp));
      }
    } else { // BitSet
      const std::string wTy = "FixedArray<u64," + std::to_string(ci.wordCount) + ">";
      auto getWs = [&](const std::string &p) { return mkPropGet(mkLocal(p, ci.synthTypeId, sp), ci.synthTypeId, "words", 0, wTy, sp); };
      if (op == "set" || op == "clear" || op == "has" || op == "toggle") {
        hf.returnType = (op == "has") ? "bool" : "void";
        hf.params.push_back({"i", "u32", false, false, -1, nullptr});
        hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("i", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
        hf.body.push_back(mkVar("wi", "u32", false, mkBin(">>>", "u32", mkLocal("i", "u32", sp), mkU32(6, sp), sp), sp));
        hf.body.push_back(mkVar("bit", "u64", false, mkBin("<<", "u64", mkU64(1, sp), mkConv("u64", "wrap", mkBin("&", "u32", mkLocal("i", "u32", sp), mkU32(63, sp), sp), sp), sp), sp));
        hf.body.push_back(mkVar("w", "u64", false, mkElemGet(getWs("c"), mkLocal("wi", "u32", sp), "u64", sp), sp));
        if (op == "has") {
          hf.body.push_back(mkRet(mkBin("!==", "bool", mkBin("&", "u64", mkLocal("w", "u64", sp), mkLocal("bit", "u64", sp), sp), mkU64(0, sp), sp), sp));
        } else {
          std::unique_ptr<HirExpr> nv;
          if (op == "set") nv = mkBin("|", "u64", mkLocal("w", "u64", sp), mkLocal("bit", "u64", sp), sp);
          else if (op == "toggle") nv = mkBin("^", "u64", mkLocal("w", "u64", sp), mkLocal("bit", "u64", sp), sp);
          else nv = mkBin("&", "u64", mkLocal("w", "u64", sp), mkBin("^", "u64", mkLocal("bit", "u64", sp), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp);
          hf.body.push_back(mkExprStmt(mkElemSet(getWs("c"), mkLocal("wi", "u32", sp), std::move(nv), "u64", sp), sp));
        }
      } else if (op == "count") {
        hf.returnType = "u32";
        std::string pcId = ensurePopcnt64(sp);
        hf.body.push_back(mkVar("sum", "u32", true, mkU32(0, sp), sp));
        hf.body.push_back(mkVar("k", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkAssign("sum", "u32", mkBin("+", "u32", mkLocal("sum", "u32", sp),
                                                  mkCall(pcId, "__tsfg_p4_popcnt64", "u32", mkExpr1(mkElemGet(getWs("c"), mkLocal("k", "u32", sp), "u64", sp)), sp), sp), sp));
        lb.push_back(mkAssign("k", "u32", mkBin("+", "u32", mkLocal("k", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("k", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
        hf.body.push_back(mkRet(mkLocal("sum", "u32", sp), sp));
      } else if (op == "next_set_bit") {
        hf.returnType = "i32"; hf.params.push_back({"from", "u32", false, false, -1, nullptr});
        std::string ctzId = ensureCtz64(sp);
        hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("from", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkRet(mkI32(-1, sp), sp)), {}, sp));
        hf.body.push_back(mkVar("w", "u32", true, mkBin(">>>", "u32", mkLocal("from", "u32", sp), mkU32(6, sp), sp), sp));
        hf.body.push_back(mkVar("mask", "u64", true, mkBin("<<", "u64", mkU64(0xFFFFFFFFFFFFFFFFULL, sp),
                                                           mkConv("u64", "wrap", mkBin("&", "u32", mkLocal("from", "u32", sp), mkU32(63, sp), sp), sp), sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkVar("v", "u64", false, mkBin("&", "u64", mkElemGet(getWs("c"), mkLocal("w", "u32", sp), "u64", sp), mkLocal("mask", "u64", sp), sp), sp));
        lb.push_back(mkIf(mkBin("!==", "bool", mkLocal("v", "u64", sp), mkU64(0, sp), sp),
                          mkStmt1(mkRet(mkConv("i32", "wrap", mkBin("+", "u32", mkBin("<<", "u32", mkLocal("w", "u32", sp), mkU32(6, sp), sp), mkCall(ctzId, "__tsfg_p4_ctz64", "u32", mkExpr1(mkLocal("v", "u64", sp)), sp), sp), sp), sp)), {}, sp));
        lb.push_back(mkAssign("mask", "u64", mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp));
        lb.push_back(mkAssign("w", "u32", mkBin("+", "u32", mkLocal("w", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("w", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
        hf.body.push_back(mkRet(mkI32(-1, sp), sp));
      } else if (op == "union_with" || op == "intersect_with" || op == "difference_with") {
        hf.returnType = "void"; hf.params.push_back({"other", ci.synthTypeId, false, false, -1, nullptr});
        hf.body.push_back(mkVar("k", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        auto lhsW = mkElemGet(getWs("c"), mkLocal("k", "u32", sp), "u64", sp);
        auto rhsW = mkElemGet(getWs("other"), mkLocal("k", "u32", sp), "u64", sp);
        auto nv = (op == "union_with") ? mkBin("|", "u64", std::move(lhsW), std::move(rhsW), sp)
                  : (op == "intersect_with") ? mkBin("&", "u64", std::move(lhsW), std::move(rhsW), sp)
                  : mkBin("&", "u64", std::move(lhsW), mkBin("^", "u64", std::move(rhsW), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp);
        lb.push_back(mkExprStmt(mkElemSet(getWs("c"), mkLocal("k", "u32", sp), std::move(nv), "u64", sp), sp));
        lb.push_back(mkAssign("k", "u32", mkBin("+", "u32", mkLocal("k", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("k", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
      } else if (op == "reset") {
        hf.returnType = "void";
        hf.body.push_back(mkVar("k", "u32", true, mkU32(0, sp), sp));
        std::vector<HirStmt> lb;
        lb.push_back(mkExprStmt(mkElemSet(getWs("c"), mkLocal("k", "u32", sp), mkU64(0, sp), "u64", sp), sp));
        lb.push_back(mkAssign("k", "u32", mkBin("+", "u32", mkLocal("k", "u32", sp), mkU32(1, sp), sp), sp));
        hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("k", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
      }
    }
    helpers.push_back(std::move(hf));
    return id;
  }

  // Synthesize Path 2 zero-GC ScratchSpan helpers for FixedMap / FixedSet / BitSet.
std::string P4Lowerer::ensureScratchMapSetHelper(const P4ContainerInfo &ci, llvm::StringRef op, const HirSpan &sp) {
    std::string id = "p4:sm_" + ci.synthTypeName + "_" + op.str();
    if (!createdHelpers.insert(id).second) return id;
    const bool isMap = (ci.kind == "FixedMap");
    const std::string hashId = ensureHashHelper(ci.elemOrKey, sp);
    const std::string kTy = normalizeKeyScalar(ci.elemOrKey);
    const std::string stTy = "ScratchSpan<u8>";
    const std::string ksTy = "ScratchSpan<" + kTy + ">";
    std::vector<std::pair<std::string, std::string>> vs;
    if (isMap) {
      for (size_t i = 0; i < ci.valLeaves.size(); ++i) {
        vs.push_back({"v" + std::to_string(i), "ScratchSpan<" + ci.valLeaves[i].scalar + ">"});
      }
    }
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_sm_" + ci.synthTypeName + "_" + op.str();
    hf.kind = "function"; hf.span = sp;
    hf.params.push_back({"st", stTy, false, false, -1, nullptr});
    if (op != "clear") hf.params.push_back({"ks", ksTy, false, false, -1, nullptr});
    if (isMap && (op == "set" || op == "get" || op == "delete" || op == "value_at")) {
      for (const auto &[vn, vty] : vs) hf.params.push_back({vn, vty, false, false, -1, nullptr});
    }
    auto probeInit = [&]() {
      hf.body.push_back(mkVar("p", "u32", true,
                              mkConv("u32", "wrap", mkBin("%", "u64",
                                                          mkCall(hashId, "__tsfg_p4_hash", "u64", mkExpr1(mkLocal("k", kTy, sp)), sp),
                                                          mkU64(ci.cap, sp), sp), sp), sp));
      hf.body.push_back(mkVar("steps", "u32", true, mkU32(0, sp), sp));
    };
    auto probeNext = [&](std::vector<HirStmt> &lb) {
      lb.push_back(mkAssign("p", "u32", mkBin("%", "u32", mkBin("+", "u32", mkLocal("p", "u32", sp), mkU32(1, sp), sp), mkU32(ci.cap, sp), sp), sp));
      lb.push_back(mkAssign("steps", "u32", mkBin("+", "u32", mkLocal("steps", "u32", sp), mkU32(1, sp), sp), sp));
    };
    auto readValAt = [&](const std::string &idxVar) {
      size_t cur = 0;
      return mkReconstructValue(prog, ci.valTy, ci.valLeaves, cur, [&](const LeafDesc &lf) {
        size_t li = &lf - ci.valLeaves.data();
        return mkElemGet(mkLocal("v" + std::to_string(li), "ScratchSpan<" + lf.scalar + ">", sp),
                         mkLocal(idxVar, "u32", sp), lf.scalar, sp);
      }, sp);
    };

    if (op == "set" || op == "add") {
      hf.returnType = "bool"; // true iff a new slot was inserted (caller increments `size`).
      hf.params.push_back({"k", kTy, false, false, -1, nullptr});
      if (isMap) {
        for (size_t i = 0; i < ci.valLeaves.size(); ++i) {
          hf.params.push_back({"nv" + std::to_string(i), ci.valLeaves[i].scalar, false, false, -1, nullptr});
        }
      }
      probeInit();
      std::vector<HirStmt> lb;
      std::vector<HirStmt> insB;
      insB.push_back(mkExprStmt(mkElemSet(mkLocal("st", stTy, sp), mkLocal("p", "u32", sp), mkInt("u8", 1, sp), "u8", sp), sp));
      insB.push_back(mkExprStmt(mkElemSet(mkLocal("ks", ksTy, sp), mkLocal("p", "u32", sp), mkLocal("k", kTy, sp), kTy, sp), sp));
      if (isMap) {
        for (size_t i = 0; i < ci.valLeaves.size(); ++i) {
          insB.push_back(mkExprStmt(mkElemSet(mkLocal(vs[i].first, vs[i].second, sp), mkLocal("p", "u32", sp),
                                              mkLocal("nv" + std::to_string(i), ci.valLeaves[i].scalar, sp), ci.valLeaves[i].scalar, sp), sp));
        }
      }
      insB.push_back(mkRet(mkBool(true, sp), sp));
      lb.push_back(mkIf(mkBin("===", "bool", mkElemGet(mkLocal("st", stTy, sp), mkLocal("p", "u32", sp), "u8", sp), mkInt("u8", 0, sp), sp), std::move(insB), {}, sp));
      std::vector<HirStmt> hitB;
      if (isMap) {
        for (size_t i = 0; i < ci.valLeaves.size(); ++i) {
          hitB.push_back(mkExprStmt(mkElemSet(mkLocal(vs[i].first, vs[i].second, sp), mkLocal("p", "u32", sp),
                                              mkLocal("nv" + std::to_string(i), ci.valLeaves[i].scalar, sp), ci.valLeaves[i].scalar, sp), sp));
        }
      }
      hitB.push_back(mkRet(mkBool(false, sp), sp));
      lb.push_back(mkIf(mkKeyEq(mkElemGet(mkLocal("ks", ksTy, sp), mkLocal("p", "u32", sp), kTy, sp),
                                mkLocal("k", kTy, sp), kTy, sp), std::move(hitB), {}, sp));
      probeNext(lb);
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("steps", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
      hf.body.push_back(mkTrapBounds(sp));
      hf.body.push_back(mkRet(mkBool(false, sp), sp));
    } else if (op == "get" || op == "has") {
      const bool isGet = (op == "get");
      hf.returnType = isGet ? (ci.valTy + "|undefined") : "bool";
      hf.params.push_back({"k", kTy, false, false, -1, nullptr});
      probeInit();
      std::vector<HirStmt> lb;
      lb.push_back(mkIf(mkBin("===", "bool", mkElemGet(mkLocal("st", stTy, sp), mkLocal("p", "u32", sp), "u8", sp), mkInt("u8", 0, sp), sp), mkStmt1(mkRet(isGet ? mkUndef(hf.returnType, sp) : mkBool(false, sp), sp)), {}, sp));
      lb.push_back(mkIf(mkKeyEq(mkElemGet(mkLocal("ks", ksTy, sp), mkLocal("p", "u32", sp), kTy, sp),
                                mkLocal("k", kTy, sp), kTy, sp), mkStmt1(mkRet(isGet ? readValAt("p") : mkBool(true, sp), sp)), {}, sp));
      probeNext(lb);
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("steps", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
      hf.body.push_back(mkRet(isGet ? mkUndef(hf.returnType, sp) : mkBool(false, sp), sp));
    } else if (op == "delete") {
      hf.returnType = "bool";
      hf.params.push_back({"k", kTy, false, false, -1, nullptr});
      probeInit();
      std::vector<HirStmt> lb;
      lb.push_back(mkIf(mkBin("===", "bool", mkElemGet(mkLocal("st", stTy, sp), mkLocal("p", "u32", sp), "u8", sp), mkInt("u8", 0, sp), sp), mkStmt1(mkRet(mkBool(false, sp), sp)), {}, sp));
      std::vector<HirStmt> foundB;
      std::vector<SlotArrayRef> vRefs;
      for (const auto &[vn, vty] : vs) vRefs.push_back({vn, vty, "", "", -1});
      appendBackwardShiftDelete(foundB, kTy, ci.cap, {"st", stTy, "", "", -1}, {"ks", ksTy, "", "", -1}, vRefs, hashId, sp);
      foundB.push_back(mkRet(mkBool(true, sp), sp));
      lb.push_back(mkIf(mkKeyEq(mkElemGet(mkLocal("ks", ksTy, sp), mkLocal("p", "u32", sp), kTy, sp),
                                mkLocal("k", kTy, sp), kTy, sp), std::move(foundB), {}, sp));
      probeNext(lb);
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("steps", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
      hf.body.push_back(mkRet(mkBool(false, sp), sp));
    } else if (op == "clear") {
      hf.returnType = "void";
      hf.body.push_back(mkVar("i", "u32", true, mkU32(0, sp), sp));
      std::vector<HirStmt> lb;
      lb.push_back(mkExprStmt(mkElemSet(mkLocal("st", stTy, sp), mkLocal("i", "u32", sp), mkInt("u8", 0, sp), "u8", sp), sp));
      lb.push_back(mkAssign("i", "u32", mkBin("+", "u32", mkLocal("i", "u32", sp), mkU32(1, sp), sp), sp));
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("i", "u32", sp), mkU32(ci.cap, sp), sp), std::move(lb), sp));
    } else if (op == "key_at" || op == "value_at") {
      const bool isKey = (op == "key_at");
      hf.returnType = (isKey ? ci.elemOrKey : ci.valTy) + "|undefined";
      hf.params.push_back({"slot", "u32", false, false, -1, nullptr});
      hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("slot", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
      hf.body.push_back(mkIf(mkBin("!==", "bool", mkElemGet(mkLocal("st", stTy, sp), mkLocal("slot", "u32", sp), "u8", sp), mkInt("u8", 1, sp), sp), mkStmt1(mkRet(mkUndef(hf.returnType, sp), sp)), {}, sp));
      hf.body.push_back(mkRet(isKey ? mkElemGet(mkLocal("ks", ksTy, sp), mkLocal("slot", "u32", sp), kTy, sp) : readValAt("slot"), sp));
    }
    helpers.push_back(std::move(hf));
    return id;
  }

std::string P4Lowerer::ensureScratchBitSetHelper(const P4ContainerInfo &ci, llvm::StringRef op, const HirSpan &sp) {
    std::string id = "p4:sb_" + std::to_string(ci.cap) + "_" + op.str();
    if (!createdHelpers.insert(id).second) return id;
    const std::string wTy = "ScratchSpan<u64>";
    HirFunction hf;
    hf.id = id; hf.name = "__tsfg_p4_sb_" + std::to_string(ci.cap) + "_" + op.str();
    hf.kind = "function"; hf.span = sp;
    hf.params.push_back({"ws", wTy, false, false, -1, nullptr});
    if (op == "set" || op == "clear" || op == "has" || op == "toggle") {
      hf.returnType = (op == "has") ? "bool" : "void";
      hf.params.push_back({"i", "u32", false, false, -1, nullptr});
      hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("i", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkTrapBounds(sp)), {}, sp));
      hf.body.push_back(mkVar("wi", "u32", false, mkBin(">>>", "u32", mkLocal("i", "u32", sp), mkU32(6, sp), sp), sp));
      hf.body.push_back(mkVar("bit", "u64", false, mkBin("<<", "u64", mkU64(1, sp), mkConv("u64", "wrap", mkBin("&", "u32", mkLocal("i", "u32", sp), mkU32(63, sp), sp), sp), sp), sp));
      hf.body.push_back(mkVar("w", "u64", false, mkElemGet(mkLocal("ws", wTy, sp), mkLocal("wi", "u32", sp), "u64", sp), sp));
      if (op == "has") {
        hf.body.push_back(mkRet(mkBin("!==", "bool", mkBin("&", "u64", mkLocal("w", "u64", sp), mkLocal("bit", "u64", sp), sp), mkU64(0, sp), sp), sp));
      } else {
        auto nv = (op == "set") ? mkBin("|", "u64", mkLocal("w", "u64", sp), mkLocal("bit", "u64", sp), sp)
                  : (op == "toggle") ? mkBin("^", "u64", mkLocal("w", "u64", sp), mkLocal("bit", "u64", sp), sp)
                  : mkBin("&", "u64", mkLocal("w", "u64", sp), mkBin("^", "u64", mkLocal("bit", "u64", sp), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp);
        hf.body.push_back(mkExprStmt(mkElemSet(mkLocal("ws", wTy, sp), mkLocal("wi", "u32", sp), std::move(nv), "u64", sp), sp));
      }
    } else if (op == "count") {
      hf.returnType = "u32";
      std::string pcId = ensurePopcnt64(sp);
      hf.body.push_back(mkVar("sum", "u32", true, mkU32(0, sp), sp));
      hf.body.push_back(mkVar("k", "u32", true, mkU32(0, sp), sp));
      std::vector<HirStmt> lb;
      lb.push_back(mkAssign("sum", "u32", mkBin("+", "u32", mkLocal("sum", "u32", sp),
                                                mkCall(pcId, "__tsfg_p4_popcnt64", "u32", mkExpr1(mkElemGet(mkLocal("ws", wTy, sp), mkLocal("k", "u32", sp), "u64", sp)), sp), sp), sp));
      lb.push_back(mkAssign("k", "u32", mkBin("+", "u32", mkLocal("k", "u32", sp), mkU32(1, sp), sp), sp));
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("k", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
      hf.body.push_back(mkRet(mkLocal("sum", "u32", sp), sp));
    } else if (op == "next_set_bit") {
      hf.returnType = "i32"; hf.params.push_back({"from", "u32", false, false, -1, nullptr});
      std::string ctzId = ensureCtz64(sp);
      hf.body.push_back(mkIf(mkBin(">=", "bool", mkLocal("from", "u32", sp), mkU32(ci.cap, sp), sp), mkStmt1(mkRet(mkI32(-1, sp), sp)), {}, sp));
      hf.body.push_back(mkVar("w", "u32", true, mkBin(">>>", "u32", mkLocal("from", "u32", sp), mkU32(6, sp), sp), sp));
      hf.body.push_back(mkVar("mask", "u64", true, mkBin("<<", "u64", mkU64(0xFFFFFFFFFFFFFFFFULL, sp),
                                                         mkConv("u64", "wrap", mkBin("&", "u32", mkLocal("from", "u32", sp), mkU32(63, sp), sp), sp), sp), sp));
      std::vector<HirStmt> lb;
      lb.push_back(mkVar("v", "u64", false, mkBin("&", "u64", mkElemGet(mkLocal("ws", wTy, sp), mkLocal("w", "u32", sp), "u64", sp), mkLocal("mask", "u64", sp), sp), sp));
      lb.push_back(mkIf(mkBin("!==", "bool", mkLocal("v", "u64", sp), mkU64(0, sp), sp),
                        mkStmt1(mkRet(mkConv("i32", "wrap", mkBin("+", "u32", mkBin("<<", "u32", mkLocal("w", "u32", sp), mkU32(6, sp), sp), mkCall(ctzId, "__tsfg_p4_ctz64", "u32", mkExpr1(mkLocal("v", "u64", sp)), sp), sp), sp), sp)), {}, sp));
      lb.push_back(mkAssign("mask", "u64", mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp));
      lb.push_back(mkAssign("w", "u32", mkBin("+", "u32", mkLocal("w", "u32", sp), mkU32(1, sp), sp), sp));
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("w", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
      hf.body.push_back(mkRet(mkI32(-1, sp), sp));
    } else if (op == "union_with" || op == "intersect_with" || op == "difference_with") {
      hf.returnType = "void"; hf.params.push_back({"ow", wTy, false, false, -1, nullptr});
      hf.body.push_back(mkVar("k", "u32", true, mkU32(0, sp), sp));
      std::vector<HirStmt> lb;
      auto lW = mkElemGet(mkLocal("ws", wTy, sp), mkLocal("k", "u32", sp), "u64", sp);
      auto rW = mkElemGet(mkLocal("ow", wTy, sp), mkLocal("k", "u32", sp), "u64", sp);
      auto nv = (op == "union_with") ? mkBin("|", "u64", std::move(lW), std::move(rW), sp)
                : (op == "intersect_with") ? mkBin("&", "u64", std::move(lW), std::move(rW), sp)
                : mkBin("&", "u64", std::move(lW), mkBin("^", "u64", std::move(rW), mkU64(0xFFFFFFFFFFFFFFFFULL, sp), sp), sp);
      lb.push_back(mkExprStmt(mkElemSet(mkLocal("ws", wTy, sp), mkLocal("k", "u32", sp), std::move(nv), "u64", sp), sp));
      lb.push_back(mkAssign("k", "u32", mkBin("+", "u32", mkLocal("k", "u32", sp), mkU32(1, sp), sp), sp));
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("k", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
    } else if (op == "reset") {
      hf.returnType = "void";
      hf.body.push_back(mkVar("k", "u32", true, mkU32(0, sp), sp));
      std::vector<HirStmt> lb;
      lb.push_back(mkExprStmt(mkElemSet(mkLocal("ws", wTy, sp), mkLocal("k", "u32", sp), mkU64(0, sp), "u64", sp), sp));
      lb.push_back(mkAssign("k", "u32", mkBin("+", "u32", mkLocal("k", "u32", sp), mkU32(1, sp), sp), sp));
      hf.body.push_back(mkWhile(mkBin("<", "bool", mkLocal("k", "u32", sp), mkU32(ci.wordCount, sp), sp), std::move(lb), sp));
    }
    helpers.push_back(std::move(hf));
    return id;
  }


} // namespace tsfg::unified::p4i
