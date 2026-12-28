// SPDX-License-Identifier: MIT
#include "coro-lower.h"
#include "coro-combinators.h"
#include "coro-lower-calls.h"
#include "coro-lower-cfg.h"
#include "coro-verify.h"
#include <algorithm>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

namespace {

using namespace coro_detail;

void rewritePersistentVarsInExpr(std::unique_ptr<HirExpr> &e,
                                 const std::map<std::string, int32_t> &varToFieldIdx,
                                 const std::string &frameTypeName,
                                 const std::map<std::string, std::string> &varTypes,
                                 const std::string &frameParamName) {
  if (!e) return;
  auto fieldTypeOf = [&](const std::string &v, const std::string &fallback) {
    auto it = varTypes.find(v);
    return (it != varTypes.end() && !it->second.empty()) ? it->second : fallback;
  };
  if (e->kind == "local") {
    auto it = varToFieldIdx.find(e->name);
    if (it != varToFieldIdx.end()) {
      std::string ft = fieldTypeOf(e->name, e->type);
      e = mkPropGet(mkLocal(frameParamName, frameTypeName, e->span), frameTypeName,
                    "__slot_" + std::to_string(it->second), it->second, ft, e->span);
      return;
    }
  }
  if (e->kind == "assign" && e->left && e->left->kind == "local") {
    auto it = varToFieldIdx.find(e->left->name);
    if (it != varToFieldIdx.end()) {
      rewritePersistentVarsInExpr(e->right, varToFieldIdx, frameTypeName, varTypes, frameParamName);
      std::string ft = fieldTypeOf(e->left->name, e->type);
      e->kind = "prop_set";
      e->name = "__slot_" + std::to_string(it->second);
      e->ownerType = frameTypeName;
      e->fieldIndex = it->second;
      e->receiver = mkLocal(frameParamName, frameTypeName, e->span);
      e->left.reset();
      e->type = ft;
      return;
    }
  }
  rewritePersistentVarsInExpr(e->left, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->right, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->cond, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->thenExpr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->elseExpr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  rewritePersistentVarsInExpr(e->receiver, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  for (auto &a : e->args) rewritePersistentVarsInExpr(a, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  for (auto &p : e->props) rewritePersistentVarsInExpr(p.value, varToFieldIdx, frameTypeName, varTypes, frameParamName);
}

void rewritePersistentVarsInStmts(std::vector<HirStmt> &stmts,
                                  const std::map<std::string, int32_t> &varToFieldIdx,
                                  const std::string &frameTypeName,
                                  const std::map<std::string, std::string> &varTypes,
                                  const std::string &frameParamName) {
  for (size_t i = 0; i < stmts.size(); ++i) {
    auto &s = stmts[i];
    if (s.kind == "var") {
      auto it = varToFieldIdx.find(s.name);
      if (it != varToFieldIdx.end()) {
        rewritePersistentVarsInExpr(s.expr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
        if (s.expr) {
          s = mkPropSetStmt(mkLocal(frameParamName, frameTypeName, s.span), frameTypeName,
                            "__slot_" + std::to_string(it->second), it->second,
                            s.type.empty() ? "i64" : s.type, std::move(s.expr), s.span);
        } else {
          s.kind = "block";
          s.body.clear();
        }
        continue;
      }
    }
    rewritePersistentVarsInExpr(s.expr, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInExpr(s.cond, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInExpr(s.update, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    if (s.init) {
      std::vector<HirStmt> tmp;
      tmp.push_back(std::move(*s.init));
      rewritePersistentVarsInStmts(tmp, varToFieldIdx, frameTypeName, varTypes, frameParamName);
      *s.init = std::move(tmp[0]);
    }
    rewritePersistentVarsInStmts(s.thenStmts, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInStmts(s.elseStmts, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInStmts(s.body, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    for (auto &c : s.cases) {
      rewritePersistentVarsInExpr(c.test, varToFieldIdx, frameTypeName, varTypes, frameParamName);
      rewritePersistentVarsInStmts(c.body, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    }
    rewritePersistentVarsInStmts(s.catchBody, varToFieldIdx, frameTypeName, varTypes, frameParamName);
    rewritePersistentVarsInStmts(s.finallyBody, varToFieldIdx, frameTypeName, varTypes, frameParamName);
  }
}

std::unique_ptr<HirExpr> mkFixedSecTicksExpr(std::unique_ptr<HirExpr> secExpr, const HirSpan &sp) {
  auto hz = std::make_unique<HirExpr>();
  hz->kind = "float_lit";
  hz->type = "f32";
  hz->floatVal = "60.0";
  hz->span = sp;
  auto ceilCall = std::make_unique<HirExpr>();
  ceilCall->kind = "math_op";
  ceilCall->op = "ceil";
  ceilCall->type = "f64";
  ceilCall->span = sp;
  ceilCall->args.push_back(mkBin("*", "f32", std::move(secExpr), std::move(hz), sp));
  return mkConv("u32", "checked", std::move(ceilCall), sp);
}

void emitWaitHeaderWrites(std::vector<HirStmt> &out, const HirExpr *waitExpr,
                          const std::string &frameParam, const std::string &frameTypeName,
                          int32_t signalMaskFieldIdx, uint16_t stateId, const HirSpan &sp) {
  auto frameRef = [&]() { return mkLocal(frameParam, frameTypeName, sp); };
  const bool isDirectWait = waitExpr && waitExpr->kind == "call" &&
      (waitExpr->target == "builtin:waitNextTick" ||
       waitExpr->target == "builtin:waitTicks" ||
       waitExpr->target == "builtin:waitFixedSeconds" ||
       waitExpr->target == "builtin:waitSignal" ||
       waitExpr->target == "builtin:waitTicksOrSignal");
  if (!isDirectWait && waitExpr && stripNullish(waitExpr->type) == "YieldWait") {
    const std::string sfx = std::to_string(stateId);
    const std::string ywTmp = "__coro_yw_" + sfx;
    const std::string wkTmp = "__coro_ywk_" + sfx;
    const std::string wpTmp = "__coro_ywp_" + sfx;
    out.push_back(mkVar(ywTmp, "YieldWait", false, cloneE(waitExpr), sp));
    out.push_back(mkVar(wkTmp, "u8", false,
                        mkPropGet(mkLocal(ywTmp, "YieldWait", sp), "YieldWait", "kind", 0, "u8", sp), sp));
    out.push_back(mkPropSetStmt(frameRef(), frameTypeName, "waitKind", kCoroFieldWaitKind, "u8",
                                mkLocal(wkTmp, "u8", sp), sp));
    out.push_back(mkVar(wpTmp, "u32", true,
                        mkPropGet(mkLocal(ywTmp, "YieldWait", sp), "YieldWait", "argU32", 1, "u32", sp), sp));
    {
      HirStmt fs;
      fs.kind = "if";
      fs.cond = mkBin("===", "bool", mkConv("u32", "wrap", mkLocal(wkTmp, "u8", sp), sp),
                      mkU32(kCoroWaitFixedSec, sp), sp);
      auto f32Read = mkPropGet(mkLocal(ywTmp, "YieldWait", sp), "YieldWait", "argF32", 2, "f32", sp);
      fs.thenStmts.push_back(mkAssign(wpTmp, "u32", mkFixedSecTicksExpr(std::move(f32Read), sp), sp));
      fs.span = sp;
      out.push_back(std::move(fs));
    }
    out.push_back(mkPropSetStmt(frameRef(), frameTypeName, "wakeParam", kCoroFieldWakeParam, "u32",
                                mkLocal(wpTmp, "u32", sp), sp));
    if (signalMaskFieldIdx >= 0) {
      const std::string smTmp = "__coro_ysm_" + sfx;
      out.push_back(mkVar(smTmp, "u32", true, mkU32(0, sp), sp));
      HirStmt ms;
      ms.kind = "if";
      ms.cond = mkBin("===", "bool", mkConv("u32", "wrap", mkLocal(wkTmp, "u8", sp), sp),
                      mkU32(kCoroWaitTicksOrSignal, sp), sp);
      auto f32Read = mkPropGet(mkLocal(ywTmp, "YieldWait", sp), "YieldWait", "argF32", 2, "f32", sp);
      ms.thenStmts.push_back(mkAssign(smTmp, "u32",
          mkBitcast("coro_bitcast_f32_u32", "u32", std::move(f32Read), sp), sp));
      ms.span = sp;
      out.push_back(std::move(ms));
      out.push_back(mkPropSetStmt(frameRef(), frameTypeName, kCoroSignalMaskSlotName,
                                  signalMaskFieldIdx, "u32", mkLocal(smTmp, "u32", sp), sp));
    }
    return;
  }
  uint8_t kind = kCoroWaitNextTick;
  std::unique_ptr<HirExpr> argU32 = mkU32(0, sp), sigMask;
  if (isDirectWait) {
    const std::string &tgt = waitExpr->target;
    if (tgt == "builtin:waitNextTick") {
      kind = kCoroWaitNextTick;
    } else if (tgt == "builtin:waitTicks") {
      kind = kCoroWaitTicks;
      if (!waitExpr->args.empty()) argU32 = cloneE(waitExpr->args[0].get());
    } else if (tgt == "builtin:waitFixedSeconds") {
      kind = kCoroWaitFixedSec;
      if (!waitExpr->args.empty()) {
        argU32 = mkFixedSecTicksExpr(cloneE(waitExpr->args[0].get()), sp);
      }
    } else if (tgt == "builtin:waitSignal") {
      kind = kCoroWaitSignal;
      if (!waitExpr->args.empty()) argU32 = cloneE(waitExpr->args[0].get());
    } else if (tgt == "builtin:waitTicksOrSignal") {
      kind = kCoroWaitTicksOrSignal;
      if (waitExpr->args.size() >= 1) argU32 = cloneE(waitExpr->args[0].get());
      if (waitExpr->args.size() >= 2) sigMask = cloneE(waitExpr->args[1].get());
    }
  }
  out.push_back(mkPropSetStmt(frameRef(), frameTypeName, "waitKind", kCoroFieldWaitKind, "u8", mkU32(kind, sp), sp));
  out.push_back(mkPropSetStmt(frameRef(), frameTypeName, "wakeParam", kCoroFieldWakeParam, "u32", std::move(argU32), sp));
  if (signalMaskFieldIdx >= 0) {
    out.push_back(mkPropSetStmt(frameRef(), frameTypeName, kCoroSignalMaskSlotName, signalMaskFieldIdx, "u32",
                                sigMask ? std::move(sigMask) : mkU32(0, sp), sp));
  }
}

void ensureHelperTypes(HirProgram &prog) {
  int32_t maxTid = 100;
  for (const auto &td : prog.types) {
    if (td.numericTypeId > maxTid) maxTid = td.numericTypeId;
  }
  if (!prog.findType("YieldWait")) {
    HirTypeDecl yw;
    yw.id = "builtin:YieldWait";
    yw.name = "YieldWait";
    yw.kind = "value";
    yw.numericTypeId = ++maxTid;
    yw.fields.push_back({"kind", "u8", 0, true, false, false, nullptr});
    yw.fields.push_back({"argU32", "u32", 1, true, false, false, nullptr});
    yw.fields.push_back({"argF32", "f32", 2, true, false, false, nullptr});
    prog.types.push_back(std::move(yw));
  }
  if (!prog.findType("CoroStep")) {
    HirTypeDecl cs;
    cs.id = "builtin:CoroStep";
    cs.name = "CoroStep";
    cs.kind = "value";
    cs.numericTypeId = ++maxTid;
    cs.fields.push_back({"done", "bool", 0, true, false, false, nullptr});
    cs.fields.push_back({"yielded", "YieldWait", 1, true, false, false, nullptr});
    cs.fields.push_back({"returned", "unknown", 2, true, false, false, nullptr});
    prog.types.push_back(std::move(cs));
  }
  prog.buildIndexes();
}

void updateClosureParentId(std::vector<HirFunction> &fns, const std::string &oldId,
                           const std::string &newId) {
  for (auto &fn : fns) {
    if (fn.parentFnId == oldId) fn.parentFnId = newId;
  }
}

void emitNullAllRefSlots(std::vector<HirStmt> &out, const CoroLivenessResult &lv,
                         const std::string &frameParam, const std::string &frameTypeName,
                         const HirSpan &sp) {
  for (const auto &sl : lv.slots) {
    if (sl.isRef) {
      out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                  sl.fieldName, sl.fieldIndex, sl.type, mkNull(sp), sp));
    }
  }
}

void emitSetExcStateStmt(std::vector<HirStmt> &out, const CoroLivenessResult &lv,
                         const std::string &frameParam, const std::string &frameTypeName,
                         int32_t excId, const HirSpan &sp) {
  if (!lv.hasExcState || lv.excStateFieldIdx < 0) return;
  out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                              kCoroExcStateSlotName, lv.excStateFieldIdx, "i32",
                              mkI32(excId, sp), sp));
}

struct CoroLowerState {
  HirProgram &prog;
  CoroModuleInfo &info;
  std::map<std::string, std::string> origReturnTypeByFnId;
  std::map<std::string, uint64_t> frameBytesByFnId;
  std::map<std::string, uint64_t> frameAlignByFnId;
  std::map<std::string, FormBInlineTemplate> formBTemplates;
  int32_t nextTypeId = 1000;
  std::vector<HirFunction> synthesizedFns;
  std::vector<HirTypeDecl> synthesizedTypes;

  void lookupSubCoroSig(const std::string &subFnId, std::string &retTyOut,
                        std::string &inTyOut, bool &isVoidOut) const {
    retTyOut = "unknown";
    inTyOut = "u32";
    isVoidOut = false;
    auto it = origReturnTypeByFnId.find(subFnId);
    if (it == origReturnTypeByFnId.end()) return;
    std::string yT, rT, nT;
    parseCoroTypeArgs(stripNullish(it->second), yT, rT, nT);
    isVoidOut = (rT == "void");
    retTyOut = isVoidOut ? "bool" : (rT.empty() ? "unknown" : rT);
    inTyOut = (nT == "void" || nT.empty()) ? "u32" : nT;
  }

  // Attach union-shared inline subframe fields on a Form B caller `HirTypeDecl` for every
  // `yield*` delegate state targeting an already-lowered Form B callee.
  void attachFormBInlineSubframes(
      const CoroCfg &cfg, HirTypeDecl &ftd,
      std::map<uint16_t, std::map<int32_t, int32_t>> &subFieldMapByState) {
    bool hasHdr = false;
    int32_t hdrIdx[4] = {-1, -1, -1, -1};
    std::map<std::string, std::vector<int32_t>> poolByType;

    auto nextFieldIdx = [&]() { return static_cast<int32_t>(ftd.fields.size()); };
    auto ensureHdr = [&]() {
      if (hasHdr) return;
      hasHdr = true;
      const char *names[4] = {"__coro_sub_hdr_state", "__coro_sub_hdr_waitKind",
                              "__coro_sub_hdr_coroFlags", "__coro_sub_hdr_wakeParam"};
      const char *types[4] = {"u16", "u8", "u8", "u32"};
      for (int i = 0; i < 4; ++i) {
        hdrIdx[i] = nextFieldIdx();
        ftd.fields.push_back({names[i], types[i], hdrIdx[i], false, false, false, nullptr});
      }
    };

    for (const auto &blk : cfg.blocks) {
      if (blk.term != CoroTermKind::Suspend || !blk.isDelegate) continue;
      auto tit = formBTemplates.find(blk.subCoroFnId);
      if (tit == formBTemplates.end()) continue;
      ensureHdr();
      auto &fmap = subFieldMapByState[blk.stateId];
      for (int i = 0; i < 4; ++i) fmap[i] = hdrIdx[i];

      std::map<std::string, size_t> usedPerType;
      for (const auto &cf : tit->second.fields) {
        if (cf.index < 4) continue;
        std::string key = cf.type;
        auto &pool = poolByType[key];
        size_t pos = usedPerType[key]++;
        if (pos >= pool.size()) {
          int32_t fi = nextFieldIdx();
          ftd.fields.push_back({"__coro_sub_" + sanitizeId(key) + "_" + std::to_string(pos),
                                cf.type, fi, false, false, false, nullptr});
          pool.push_back(fi);
        }
        fmap[cf.index] = pool[pos];
      }
    }
  }

  void emitSubFieldCopyToParent(std::vector<HirStmt> &out,
                                const FormBInlineTemplate &subTpl,
                                const std::map<int32_t, int32_t> &fmap,
                                int32_t parentSignalMaskFieldIdx,
                                const std::string &frameParam,
                                const std::string &frameTypeName,
                                const HirSpan &sp) {
    auto rdSub = [&](int32_t childIdx, const std::string &ty) {
      int32_t pi = fmap.at(childIdx);
      return mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                       "__slot_" + std::to_string(pi), pi, ty, sp);
    };
    out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                "waitKind", kCoroFieldWaitKind, "u8",
                                rdSub(kCoroFieldWaitKind, "u8"), sp));
    out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                "wakeParam", kCoroFieldWakeParam, "u32",
                                rdSub(kCoroFieldWakeParam, "u32"), sp));
    if (subTpl.hasSignalMask && subTpl.signalMaskFieldIdx >= 0 && parentSignalMaskFieldIdx >= 0) {
      out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                  kCoroSignalMaskSlotName, parentSignalMaskFieldIdx, "u32",
                                  rdSub(subTpl.signalMaskFieldIdx, "u32"), sp));
    }
  }

  bool lowerOneCoroutine(HirFunction &fn, std::string &errorOut) {
    const bool isVal = isValueCoroutineFn(fn);
    const std::string stepId = "coro_step:" + fn.id;
    const std::string stepName = "__coro_step_" + sanitizeId(fn.name);
    const std::string frameTypeId = "coro_frame:" + fn.id;
    const std::string frameTypeName = "__CoroFrame_" + sanitizeId(fn.name);
    const HirSpan sp = fn.span;

    std::string yT, rT, nT;
    parseCoroTypeArgs(stripNullish(fn.returnType), yT, rT, nT);

    // Step 1: ANF normalization + Map/Set snapshot hoisting.
    std::map<std::string, std::string> anfVarTypes;
    std::vector<HirStmt> normBody = std::move(fn.body);
    normalizeCoroBody(fn.params, normBody, anfVarTypes);

    // Step 2: Build flat CoroCfg with semantic anchors.
    CoroCfg cfg;
    buildCoroCfg(prog, anfVarTypes, normBody, cfg);
    if (!cfg.blocks.empty() && cfg.blocks.back().term == CoroTermKind::None) {
      cfg.blocks.back().term = CoroTermKind::Return;
      cfg.blocks.back().valueExpr = mkUndef(sp);
      cfg.blocks.back().span = sp;
    }

    // Compute max Form B inline delegate subframe size & propagate child signalMask flag.
    uint64_t maxSubBytes = 0;
    uint64_t maxSubAlign = 8;
    if (isVal && cfg.hasDelegate) {
      for (const auto &blk : cfg.blocks) {
        if (blk.term == CoroTermKind::Suspend && blk.isDelegate && !blk.subCoroFnId.empty()) {
          auto bit = frameBytesByFnId.find(blk.subCoroFnId);
          auto ait = frameAlignByFnId.find(blk.subCoroFnId);
          if (bit != frameBytesByFnId.end()) maxSubBytes = std::max(maxSubBytes, bit->second);
          if (ait != frameAlignByFnId.end()) maxSubAlign = std::max(maxSubAlign, ait->second);
          auto tit = formBTemplates.find(blk.subCoroFnId);
          if (tit != formBTemplates.end() && tit->second.hasSignalMask) {
            cfg.hasSignalMask = true;
          }
        }
      }
    }

    // Step 3: Liveness, coloring, CompactObj8 check, dead RefSlot nulling, layout hash.
    CoroLivenessResult lv;
    if (!computeCoroLivenessAndLayout(prog, fn, isVal, cfg, stepId, fn.needsEnv,
                                      maxSubBytes, maxSubAlign, lv, errorOut)) {
      return false;
    }
    frameBytesByFnId[fn.id] = lv.frameBytes;
    frameAlignByFnId[fn.id] = lv.frameAlign;

    // Step 4: Create CoroFrame HirTypeDecl (`0..3` = 8 B header, then `ref_slots`, then `val_slots`).
    HirTypeDecl ftd;
    ftd.id = frameTypeId;
    ftd.name = frameTypeName;
    ftd.kind = isVal ? "component" : "class";
    ftd.numericTypeId = ++nextTypeId;
    ftd.layoutHash = lv.coroLayoutHash;
    ftd.fields.push_back({"state", "u16", kCoroFieldState, false, false, false, nullptr});
    ftd.fields.push_back({"waitKind", "u8", kCoroFieldWaitKind, false, false, false, nullptr});
    ftd.fields.push_back({"coroFlags", "u8", kCoroFieldFlags, false, false, false, nullptr});
    ftd.fields.push_back({"wakeParam", "u32", kCoroFieldWakeParam, false, false, false, nullptr});
    for (const auto &sl : lv.slots) {
      ftd.fields.push_back({sl.fieldName, sl.type, sl.fieldIndex, false, false, false, nullptr});
    }

    std::map<uint16_t, std::map<int32_t, int32_t>> subFieldMapByState;
    if (isVal && cfg.hasDelegate) {
      attachFormBInlineSubframes(cfg, ftd, subFieldMapByState);
    }
    std::map<uint16_t, CombinatorSlotLayout> combLayoutsByState;
    if (isVal) {
      for (const auto &blk : cfg.blocks) {
        if (blk.term == CoroTermKind::Suspend && !blk.combinatorKind.empty()) {
          CombinatorSlotLayout cl;
          attachCombinatorInlineSlots(blk.stateId, blk.combinatorKind, blk.combinatorSubFnIds,
                                      formBTemplates, prog, ftd, cl);
          for (auto &spm : lv.suspendPoints) {
            if (spm.stateId == blk.stateId) {
              for (const auto &rs : cl.reflectionSlots) spm.liveSlots.push_back(rs);
              std::sort(spm.liveSlots.begin(), spm.liveSlots.end(),
                        [](const CoroLiveSlotMeta &a, const CoroLiveSlotMeta &b) {
                          if (a.slotOffset != b.slotOffset) return a.slotOffset < b.slotOffset;
                          return a.name < b.name;
                        });
              break;
            }
          }
          combLayoutsByState[blk.stateId] = std::move(cl);
        }
      }
    }

    // Record `.tmeta 1.4.0` reflection metadata.
    CoroReflectionMeta meta;
    meta.fnId = fn.id;
    meta.fnName = fn.name;
    meta.stepFnId = stepId;
    meta.coroLayoutHash = lv.coroLayoutHash;
    meta.isValueCoroutine = isVal;
    meta.useCompactObj8 = lv.useCompactObj8;
    meta.hasSignalMask = lv.hasSignalMask;
    meta.hasOwnEnv = lv.hasOwnEnv;
    meta.hasFinally = cfg.hasFinallyAcrossYield;
    meta.hasDelegate = cfg.hasDelegate;
    meta.stateCount = cfg.suspendCount;
    meta.refSlotCount = lv.refSlotCount;
    meta.valBytes = lv.valBytes;
    meta.valWords8b = lv.valWords8b;
    meta.frameBytes = lv.frameBytes;
    meta.frameAlign = lv.frameAlign;
    meta.signalMaskOffset = lv.signalMaskOffset;
    meta.subFrameBytes = lv.subFrameBytes;
    meta.subFrameOffset = lv.subFrameOffset;
    meta.frameTypeId = frameTypeId;
    meta.frameTypeName = frameTypeName;
    meta.suspendPoints = lv.suspendPoints;

    size_t metaIdx = info.coroutines.size();
    info.coroutines.push_back(std::move(meta));
    info.byFnId[fn.id] = metaIdx;
    info.byStepFnId[stepId] = metaIdx;
    info.stepFnIdByCoroFnId[fn.id] = stepId;
    info.frameTypeIdByCoroFnId[fn.id] = frameTypeId;
    info.coroFnIds.insert(fn.id);
    if (isVal) info.valueCoroFnIds.insert(fn.id);
    info.stepFnIds.insert(stepId);
    if (cfg.hasFinallyAcrossYield) info.hasFinallyCoroFnIds.insert(fn.id);

    // Step 5a: Synthesize `__coro_step_<name>(frame, input, action)`.
    const std::string frameParam = "__coro_frame";
    const std::string inputParam = "__coro_input";
    const std::string actionParam = "__coro_action";
    const std::string prevStateVar = "__coro_prev_state";
    const std::string stepRetTy = (rT == "void") ? "bool" : rT;
    const std::string inputTy = (nT == "void" || nT.empty()) ? "u32" : nT;

    HirFunction stepFn;
    stepFn.id = stepId;
    stepFn.name = stepName;
    stepFn.kind = "function";
    stepFn.modulePath = fn.modulePath;
    stepFn.parentFnId = fn.parentFnId;
    stepFn.returnType = stepRetTy;
    stepFn.needsEnv = lv.hasOwnEnv;
    stepFn.ownEnvSlots = fn.ownEnvSlots;
    stepFn.span = sp;
    stepFn.params.push_back({frameParam, frameTypeName, false, false, -1, nullptr});
    stepFn.params.push_back({inputParam, inputTy, false, false, -1, nullptr});
    stepFn.params.push_back({actionParam, "u32", false, false, -1, nullptr});

    updateClosureParentId(prog.functions, fn.id, stepId);

    auto &sb = stepFn.body;
    sb.push_back(mkVar(prevStateVar, "i32", false,
                       mkConv("i32", "wrap",
                              mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                        "state", kCoroFieldState, "u16", sp), sp), sp));
    // Re-entrancy self-lock guard: STATE_RUNNING (65532) -> TSFG_TRAP_BORROW_CONFLICT (5)
    {
      HirStmt g; g.kind = "if";
      g.cond = mkBin("===", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateRunning, sp), sp);
      g.thenStmts.push_back(mkCoroTrap(5, sp));
      sb.push_back(std::move(g));
    }
    // Cancel fast-paths before faulted guard:
    // - STATE_CANCELLED / STATE_COMPLETED / STATE_FAULTED -> idempotent done return
    // - STATE_CREATED (0) -> null RefSlots, set STATE_CANCELLED, return done immediately
    {
      auto doneVal = [&]() { return rT == "void" ? mkBool(true, sp) : mkDefaultVal(rT, sp); };
      HirStmt cIf; cIf.kind = "if";
      cIf.cond = mkBin("===", "bool", mkLocal(actionParam, "u32", sp), mkU32(kCoroActionCancel, sp), sp);
      HirStmt termC; termC.kind = "if";
      termC.cond = mkBin(">=", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateCancelled, sp), sp);
      termC.thenStmts.push_back(mkReturn(doneVal(), sp));
      cIf.thenStmts.push_back(std::move(termC));
      HirStmt createdC; createdC.kind = "if";
      createdC.cond = mkBin("===", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateCreated, sp), sp);
      emitNullAllRefSlots(createdC.thenStmts, lv, frameParam, frameTypeName, sp);
      createdC.thenStmts.push_back(mkPropSetStmt(
          mkLocal(frameParam, frameTypeName, sp), frameTypeName,
          "state", kCoroFieldState, "u16", mkU32(kCoroStateCancelled, sp), sp));
      createdC.thenStmts.push_back(mkReturn(doneVal(), sp));
      cIf.thenStmts.push_back(std::move(createdC));
      sb.push_back(std::move(cIf));
    }
    // Faulted guard: STATE_FAULTED (65535) -> TSFG_TRAP_INVALID_HANDLE (13)
    {
      HirStmt g; g.kind = "if";
      g.cond = mkBin("===", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateFaulted, sp), sp);
      g.thenStmts.push_back(mkCoroTrap(13, sp));
      sb.push_back(std::move(g));
    }
    // Terminal guard: Cancelled / Completed -> idempotent return
    {
      HirStmt g; g.kind = "if";
      g.cond = mkBin(">=", "bool", mkLocal(prevStateVar, "i32", sp), mkI32(kCoroStateCancelled, sp), sp);
      g.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(true, sp) : mkDefaultVal(rT, sp), sp));
      sb.push_back(std::move(g));
    }
    // Acquire running lock (`frame.state = STATE_RUNNING = 65532`).
    sb.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                               "state", kCoroFieldState, "u16", mkU32(kCoroStateRunning, sp), sp));
    if (lv.hasOwnEnv && lv.ownEnvFieldIdx >= 0) {
      HirStmt loadEnv;
      loadEnv.kind = "coro_env_load";
      loadEnv.expr = mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                               kCoroOwnEnvSlotName, lv.ownEnvFieldIdx, kCoroEnvRefTypeName, sp);
      loadEnv.span = sp;
      sb.push_back(std::move(loadEnv));
    }

    auto blkLabel = [](uint32_t id) { return "coro_b" + std::to_string(id); };
    const bool useExcTrampoline = cfg.hasTryAcrossYield && !isVal && lv.hasExcState && lv.excStateFieldIdx >= 0;

    // Emit into `bodyOut` (which is `try.body` when `useExcTrampoline`, else `stepFn.body`).
    std::vector<HirStmt> innerBody;
    auto findDelegateFieldIdx = [&](uint16_t stateId) -> int32_t {
      auto dit = lv.delegateFieldByState.find(stateId);
      if (dit == lv.delegateFieldByState.end()) return -1;
      for (const auto &sl : lv.slots) {
        if (sl.fieldName == dit->second) return sl.fieldIndex;
      }
      return -1;
    };

    auto makeSubAccessors = [&](uint16_t stateId) -> std::pair<CoroFieldGetFn, CoroFieldSetFn> {
      const auto &fmap = subFieldMapByState.at(stateId);
      CoroFieldGetFn g = [frameParam, frameTypeName, fmap](int32_t childIdx, const std::string &ty, const HirSpan &s) {
        int32_t pi = fmap.at(childIdx);
        return mkPropGet(mkLocal(frameParam, frameTypeName, s), frameTypeName,
                         "__slot_" + std::to_string(pi), pi, ty, s);
      };
      CoroFieldSetFn st = [frameParam, frameTypeName, fmap](int32_t childIdx, const std::string &ty,
                                                            std::unique_ptr<HirExpr> val, const HirSpan &s) {
        int32_t pi = fmap.at(childIdx);
        return mkPropSetStmt(mkLocal(frameParam, frameTypeName, s), frameTypeName,
                             "__slot_" + std::to_string(pi), pi, ty, std::move(val), s);
      };
      return {g, st};
    };

    if (useExcTrampoline) {
      HirStmt excIf;
      excIf.kind = "if";
      excIf.cond = mkLocal("__coro_is_throwing", "bool", sp);
      excIf.span = sp;
      excIf.thenStmts.push_back(mkAssign("__coro_is_throwing", "bool", mkBool(false, sp), sp));
      excIf.thenStmts.push_back(mkVar("__coro_es", "i32", false,
          mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                    kCoroExcStateSlotName, lv.excStateFieldIdx, "i32", sp), sp));
      for (const auto &th : cfg.tryHandlers) {
        HirStmt br;
        br.kind = "if";
        br.cond = mkBin("===", "bool", mkLocal("__coro_es", "i32", sp),
                        mkI32(static_cast<int32_t>(th.tryId), sp), sp);
        emitSetExcStateStmt(br.thenStmts, lv, frameParam, frameTypeName,
                            static_cast<int32_t>(th.outerTryId), sp);
        if (th.hasCatch) {
          if (!th.catchVar.empty()) {
            auto cit = lv.varToFieldIndex.find(th.catchVar);
            if (cit != lv.varToFieldIndex.end()) {
              br.thenStmts.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                  "__slot_" + std::to_string(cit->second), cit->second,
                  th.catchType.empty() ? "unknown" : th.catchType,
                  mkLocal("__coro_pending_exc", "unknown", sp), sp));
            }
          }
          br.thenStmts.push_back(mkCoroGoto(blkLabel(th.catchBlock), sp));
        } else {
          auto finStmts = cloneSL(th.finallyStmts);
          rewritePersistentVarsInStmts(finStmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
          for (auto &fs : finStmts) br.thenStmts.push_back(std::move(fs));
          HirStmt rethrow;
          rethrow.kind = "throw";
          rethrow.expr = mkLocal("__coro_pending_exc", "unknown", sp);
          rethrow.span = sp;
          br.thenStmts.push_back(std::move(rethrow));
        }
        excIf.thenStmts.push_back(std::move(br));
      }
      // If `excState` didn't match any handler (0), throw back to catch outside.
      HirStmt unc;
      unc.kind = "throw";
      unc.expr = mkLocal("__coro_pending_exc", "unknown", sp);
      unc.span = sp;
      excIf.thenStmts.push_back(std::move(unc));
      innerBody.push_back(std::move(excIf));
    }

    HirStmt disp;
    disp.kind = "coro_dispatch";
    disp.expr = mkLocal(prevStateVar, "i32", sp);
    disp.span = sp;
    {
      HirSwitchCase c0;
      c0.test = mkI32(0, sp);
      c0.span = sp;
      c0.body.push_back(mkCoroGoto(blkLabel(cfg.entryBlock), sp));
      disp.cases.push_back(std::move(c0));
    }

    for (const auto &blk : cfg.blocks) {
      if (blk.term != CoroTermKind::Suspend) continue;
      HirSwitchCase ck;
      ck.test = mkI32(blk.stateId, blk.span);
      ck.span = blk.span;

      // Cancel path: reverse-order yield* delegate cancel, then innermost->outermost finally chain.
      HirStmt cancelIf;
      cancelIf.kind = "if";
      cancelIf.cond = mkBin("===", "bool", mkLocal(actionParam, "u32", blk.span),
                            mkU32(kCoroActionCancel, blk.span), blk.span);
      cancelIf.span = blk.span;
      if (isVal && !blk.combinatorKind.empty() && combLayoutsByState.count(blk.stateId)) {
        emitCombinatorCancel(blk, formBTemplates, combLayoutsByState.at(blk.stateId),
                             frameParam, frameTypeName, cancelIf.thenStmts);
      } else if (blk.isDelegate && !blk.subCoroFnId.empty()) {
        if (!isVal) {
          int32_t dfIdx = findDelegateFieldIdx(blk.stateId);
          auto sit = info.stepFnIdByCoroFnId.find(blk.subCoroFnId);
          if (dfIdx >= 0 && sit != info.stepFnIdByCoroFnId.end()) {
            std::string subRetTy, subInTy;
            bool subVoid = false;
            lookupSubCoroSig(blk.subCoroFnId, subRetTy, subInTy, subVoid);
            auto dfName = lv.delegateFieldByState[blk.stateId];
            std::vector<std::unique_ptr<HirExpr>> cArgs;
            cArgs.push_back(mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                      dfName, dfIdx, "unknown", blk.span));
            cArgs.push_back(mkDefaultVal(subInTy, blk.span));
            cArgs.push_back(mkU32(kCoroActionCancel, blk.span));
            HirStmt cs; cs.kind = "expr";
            cs.expr = mkCall(sit->second, sit->second, subRetTy, std::move(cArgs), blk.span);
            cancelIf.thenStmts.push_back(std::move(cs));
            cancelIf.thenStmts.push_back(mkPropSetStmt(
                mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                dfName, dfIdx, "unknown", mkNull(blk.span), blk.span));
          }
        } else if (formBTemplates.count(blk.subCoroFnId) && subFieldMapByState.count(blk.stateId)) {
          const auto &subTpl = formBTemplates.at(blk.subCoroFnId);
          auto [sg, ss] = makeSubAccessors(blk.stateId);
          emitInlineFormBStep(subTpl, "sub_can_" + std::to_string(blk.stateId) + "_",
                              "__coro_sub_can_" + std::to_string(blk.stateId), true,
                              sg, ss, mkDefaultVal(subTpl.inputType, blk.span),
                              kCoroActionCancel, blk.span, cancelIf.thenStmts);
        }
      }
      if (!blk.finallyChain.empty()) {
        cancelIf.thenStmts.push_back(mkPropSetStmt(
            mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
            "coroFlags", kCoroFieldFlags, "u8", mkU32(kCoroFlagInFinally, blk.span), blk.span));
        for (size_t fi = blk.finallyChain.size(); fi-- > 0;) {
          emitSetExcStateStmt(cancelIf.thenStmts, lv, frameParam, frameTypeName,
                              static_cast<int32_t>(blk.finallyChain[fi].outerTryId), blk.span);
          auto finStmts = cloneSL(blk.finallyChain[fi].stmts);
          rewritePersistentVarsInStmts(finStmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
          for (auto &fs : finStmts) cancelIf.thenStmts.push_back(std::move(fs));
        }
      }
      emitNullAllRefSlots(cancelIf.thenStmts, lv, frameParam, frameTypeName, blk.span);
      cancelIf.thenStmts.push_back(mkPropSetStmt(
          mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
          "state", kCoroFieldState, "u16", mkU32(kCoroStateCancelled, blk.span), blk.span));
      cancelIf.thenStmts.push_back(mkReturn(rT == "void" ? mkBool(true, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
      ck.body.push_back(std::move(cancelIf));

      // Resume path for Form B structured concurrency combinators (`yield* all/race`).
      if (isVal && !blk.combinatorKind.empty() && combLayoutsByState.count(blk.stateId)) {
        emitCombinatorResume(blk, formBTemplates, combLayoutsByState.at(blk.stateId), lv,
                             frameParam, frameTypeName, inputParam, inputTy,
                             rT, (rT == "void"), blkLabel(blk.resumeBlock), ck.body);
        disp.cases.push_back(std::move(ck));
        continue;
      }

      // Resume path for `yield*` delegates (both Form A and Form B!).
      if (blk.isDelegate && !blk.subCoroFnId.empty()) {
        if (!isVal) {
          int32_t dfIdx = findDelegateFieldIdx(blk.stateId);
          auto sit = info.stepFnIdByCoroFnId.find(blk.subCoroFnId);
          if (dfIdx >= 0 && sit != info.stepFnIdByCoroFnId.end()) {
            std::string subRetTy, subInTy;
            bool subVoid = false;
            lookupSubCoroSig(blk.subCoroFnId, subRetTy, subInTy, subVoid);
            auto dfName = lv.delegateFieldByState[blk.stateId];
            // If `__coro_tick_<parent>` already stepped `sub` to completion and wrote `resumeVar`,
            // consume the handoff flag without re-invoking the completed sub-coroutine.
            {
              auto fRead = mkConv("u32", "wrap",
                  mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                            "coroFlags", kCoroFieldFlags, "u8", blk.span), blk.span);
              HirStmt preDone; preDone.kind = "if";
              preDone.cond = mkBin("!==", "bool",
                  mkBin("&", "u32", cloneE(fRead.get()), mkU32(kCoroFlagSubDone, blk.span), blk.span),
                  mkU32(0, blk.span), blk.span);
              preDone.thenStmts.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                  "coroFlags", kCoroFieldFlags, "u8",
                  mkConv("u8", "wrap",
                      mkBin("&", "u32", std::move(fRead),
                            mkU32(0xFFu & ~kCoroFlagSubDone, blk.span), blk.span), blk.span),
                  blk.span));
              preDone.thenStmts.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                  dfName, dfIdx, "unknown", mkNull(blk.span), blk.span));
              preDone.thenStmts.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
              ck.body.push_back(std::move(preDone));
            }
            std::vector<std::unique_ptr<HirExpr>> sArgs;
            sArgs.push_back(mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                      dfName, dfIdx, "unknown", blk.span));
            sArgs.push_back(mkLocal(inputParam, inputTy, blk.span));
            sArgs.push_back(mkU32(kCoroActionResume, blk.span));
            ck.body.push_back(mkVar("__coro_sub_res", subRetTy, false,
                                    mkCall(sit->second, sit->second, subRetTy, std::move(sArgs), blk.span),
                                    blk.span));
            auto subState = mkPropGet(
                mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                          dfName, dfIdx, "unknown", blk.span),
                "", "state", kCoroFieldState, "u16", blk.span);
            HirStmt stillPending; stillPending.kind = "if";
            stillPending.cond = mkBin("<", "bool", mkConv("u32", "wrap", std::move(subState), blk.span),
                                      mkU32(kCoroStateCancelled, blk.span), blk.span);
            stillPending.thenStmts.push_back(mkPropSetStmt(
                mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                "state", kCoroFieldState, "u16", mkU32(blk.stateId, blk.span), blk.span));
            stillPending.thenStmts.push_back(mkReturn(
                rT == "void" ? mkBool(false, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
            ck.body.push_back(std::move(stillPending));
            if (!blk.resumeVar.empty()) {
              auto vit = lv.varToFieldIndex.find(blk.resumeVar);
              if (vit != lv.varToFieldIndex.end()) {
                ck.body.push_back(mkPropSetStmt(
                    mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                    "__slot_" + std::to_string(vit->second), vit->second,
                    subRetTy, mkLocal("__coro_sub_res", subRetTy, blk.span), blk.span));
              }
            }
            ck.body.push_back(mkPropSetStmt(
                mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                dfName, dfIdx, "unknown", mkNull(blk.span), blk.span));
            ck.body.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
            disp.cases.push_back(std::move(ck));
            continue;
          }
        } else if (formBTemplates.count(blk.subCoroFnId) && subFieldMapByState.count(blk.stateId)) {
          const auto &subTpl = formBTemplates.at(blk.subCoroFnId);
          auto [sg, ss] = makeSubAccessors(blk.stateId);
          std::string resVar = "__coro_sub_res_" + std::to_string(blk.stateId);
          emitInlineFormBStep(subTpl, "sub_res_" + std::to_string(blk.stateId) + "_",
                              resVar, true, sg, ss, mkLocal(inputParam, inputTy, blk.span),
                              kCoroActionResume, blk.span, ck.body);
          auto subState = sg(kCoroFieldState, "u16", blk.span);
          HirStmt stillPending; stillPending.kind = "if";
          stillPending.cond = mkBin("<", "bool", mkConv("u32", "wrap", std::move(subState), blk.span),
                                    mkU32(kCoroStateCancelled, blk.span), blk.span);
          emitSubFieldCopyToParent(stillPending.thenStmts, subTpl, subFieldMapByState.at(blk.stateId),
                                   lv.signalMaskFieldIdx, frameParam, frameTypeName, blk.span);
          stillPending.thenStmts.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              "state", kCoroFieldState, "u16", mkU32(blk.stateId, blk.span), blk.span));
          stillPending.thenStmts.push_back(mkReturn(
              rT == "void" ? mkBool(false, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
          ck.body.push_back(std::move(stillPending));
          if (!blk.resumeVar.empty()) {
            auto vit = lv.varToFieldIndex.find(blk.resumeVar);
            if (vit != lv.varToFieldIndex.end()) {
              ck.body.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                  "__slot_" + std::to_string(vit->second), vit->second,
                  subTpl.retType, mkLocal(resVar, subTpl.retType, blk.span), blk.span));
            }
          }
          ck.body.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
          disp.cases.push_back(std::move(ck));
          continue;
        }
      }

      // Standard resume path: deliver `input` to `resumeVar` if live, then jump to `resumeBlock`.
      if (!blk.resumeVar.empty()) {
        auto vit = lv.varToFieldIndex.find(blk.resumeVar);
        if (vit != lv.varToFieldIndex.end()) {
          ck.body.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              "__slot_" + std::to_string(vit->second), vit->second,
              blk.resumeVarType.empty() ? inputTy : blk.resumeVarType,
              mkLocal(inputParam, inputTy, blk.span), blk.span));
        }
      }
      ck.body.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
      disp.cases.push_back(std::move(ck));
    }
    innerBody.push_back(std::move(disp));

    // Emit flattened CFG blocks with exact loop fuel ticks, exc state updates, dead RefSlot nulling, env save.
    for (auto &blk : cfg.blocks) {
      innerBody.push_back(mkCoroLabel(blkLabel(blk.id), blk.span));
      if (blk.isLoopHeader) {
        HirStmt ft; ft.kind = "fuel_tick"; ft.span = blk.span;
        innerBody.push_back(std::move(ft));
      }
      rewritePersistentVarsInStmts(blk.stmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
      for (auto &st : blk.stmts) {
        if (st.kind == "coro_set_exc_state") {
          emitSetExcStateStmt(innerBody, lv, frameParam, frameTypeName, st.envSlot, st.span);
          continue;
        }
        innerBody.push_back(std::move(st));
      }
      switch (blk.term) {
      case CoroTermKind::Goto:
        innerBody.push_back(mkCoroGoto(blkLabel(blk.targetBlock), blk.span));
        break;
      case CoroTermKind::CondBr:
        rewritePersistentVarsInExpr(blk.cond, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        innerBody.push_back(mkCoroCondBr(std::move(blk.cond), blkLabel(blk.thenBlock), blkLabel(blk.elseBlock), blk.span));
        break;
      case CoroTermKind::SwitchBr: {
        rewritePersistentVarsInExpr(blk.disc, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        HirStmt sw; sw.kind = "switch"; sw.expr = std::move(blk.disc); sw.span = blk.span;
        for (auto &sc : blk.switchCases) {
          rewritePersistentVarsInExpr(sc.test, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
          HirSwitchCase nc; nc.test = std::move(sc.test); nc.span = sc.span;
          nc.body.push_back(mkCoroGoto(blkLabel(sc.targetBlock), sc.span));
          sw.cases.push_back(std::move(nc));
        }
        HirSwitchCase dc; dc.test = nullptr; dc.span = blk.span;
        dc.body.push_back(mkCoroGoto(blkLabel(blk.defaultBlock), blk.span));
        sw.cases.push_back(std::move(dc));
        innerBody.push_back(std::move(sw));
        break;
      }
      case CoroTermKind::Suspend: {
        rewritePersistentVarsInExpr(blk.waitExpr, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        bool didDelegate = false;
        if (isVal && !blk.combinatorKind.empty() && combLayoutsByState.count(blk.stateId)) {
          didDelegate = true;
          emitCombinatorInitialEntry(blk, formBTemplates, combLayoutsByState.at(blk.stateId),
                                     prog, lv, frameParam, frameTypeName, inputTy,
                                     blkLabel(blk.resumeBlock), innerBody);
        } else if (blk.isDelegate && !blk.subCoroFnId.empty()) {
          if (!isVal) {
            int32_t dfIdx = findDelegateFieldIdx(blk.stateId);
            auto sit = info.stepFnIdByCoroFnId.find(blk.subCoroFnId);
            if (dfIdx >= 0 && blk.waitExpr && sit != info.stepFnIdByCoroFnId.end()) {
              didDelegate = true;
              std::string subRetTy, subInTy;
              bool subVoid = false;
              lookupSubCoroSig(blk.subCoroFnId, subRetTy, subInTy, subVoid);
              auto dfName = lv.delegateFieldByState[blk.stateId];
              innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                                dfName, dfIdx, "unknown", std::move(blk.waitExpr), blk.span));
              // Immediately step sub-coroutine once on initial entry so `yield*` enters leaf synchronously!
              std::vector<std::unique_ptr<HirExpr>> iArgs;
              iArgs.push_back(mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                        dfName, dfIdx, "unknown", blk.span));
              iArgs.push_back(mkDefaultVal(subInTy, blk.span));
              iArgs.push_back(mkU32(kCoroActionResume, blk.span));
              std::string initRes = "__coro_sub_i_" + std::to_string(blk.stateId);
              innerBody.push_back(mkVar(initRes, subRetTy, false,
                                        mkCall(sit->second, sit->second, subRetTy, std::move(iArgs), blk.span),
                                        blk.span));
              auto subState = mkPropGet(
                  mkPropGet(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                            dfName, dfIdx, "unknown", blk.span),
                  "", "state", kCoroFieldState, "u16", blk.span);
              HirStmt doneFast; doneFast.kind = "if";
              doneFast.cond = mkBin(">=", "bool", mkConv("u32", "wrap", std::move(subState), blk.span),
                                    mkU32(kCoroStateCancelled, blk.span), blk.span);
              if (!blk.resumeVar.empty()) {
                auto vit = lv.varToFieldIndex.find(blk.resumeVar);
                if (vit != lv.varToFieldIndex.end()) {
                  doneFast.thenStmts.push_back(mkPropSetStmt(
                      mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                      "__slot_" + std::to_string(vit->second), vit->second,
                      subRetTy, mkLocal(initRes, subRetTy, blk.span), blk.span));
                }
              }
              doneFast.thenStmts.push_back(mkPropSetStmt(
                  mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                  dfName, dfIdx, "unknown", mkNull(blk.span), blk.span));
              doneFast.thenStmts.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
              innerBody.push_back(std::move(doneFast));
              innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                                "waitKind", kCoroFieldWaitKind, "u8",
                                                mkU32(kCoroWaitSubCoroDone, blk.span), blk.span));
            }
          } else if (formBTemplates.count(blk.subCoroFnId) && subFieldMapByState.count(blk.stateId)) {
            didDelegate = true;
            const auto &subTpl = formBTemplates.at(blk.subCoroFnId);
            const auto &fmap = subFieldMapByState.at(blk.stateId);
            auto [sg, ss] = makeSubAccessors(blk.stateId);
            // Zero child header & copy delegate arguments directly into inline subframe slots.
            innerBody.push_back(ss(kCoroFieldState, "u16", mkU32(kCoroStateCreated, blk.span), blk.span));
            innerBody.push_back(ss(kCoroFieldWaitKind, "u8", mkU32(kCoroWaitNextTick, blk.span), blk.span));
            innerBody.push_back(ss(kCoroFieldFlags, "u8", mkU32(0, blk.span), blk.span));
            innerBody.push_back(ss(kCoroFieldWakeParam, "u32", mkU32(0, blk.span), blk.span));
            if (const HirFunction *subOrig = prog.findFunction(blk.subCoroFnId);
                subOrig && blk.waitExpr && blk.waitExpr->kind == "call") {
              size_t ap = 0;
              for (const auto &p : subOrig->params) {
                if (p.captured) continue;
                auto argE = ap < blk.waitExpr->args.size() ? std::move(blk.waitExpr->args[ap])
                                                           : mkDefaultVal(p.type, blk.span);
                ++ap;
                auto pit = subTpl.paramFieldIdx.find(p.name);
                if (pit != subTpl.paramFieldIdx.end()) {
                  innerBody.push_back(ss(pit->second, p.type, std::move(argE), blk.span));
                }
              }
            }
            std::string initRes = "__coro_sub_i_" + std::to_string(blk.stateId);
            emitInlineFormBStep(subTpl, "sub_init_" + std::to_string(blk.stateId) + "_",
                                initRes, true, sg, ss, mkDefaultVal(subTpl.inputType, blk.span),
                                kCoroActionResume, blk.span, innerBody);
            auto subState = sg(kCoroFieldState, "u16", blk.span);
            HirStmt doneFast; doneFast.kind = "if";
            doneFast.cond = mkBin(">=", "bool", mkConv("u32", "wrap", std::move(subState), blk.span),
                                  mkU32(kCoroStateCancelled, blk.span), blk.span);
            if (!blk.resumeVar.empty()) {
              auto vit = lv.varToFieldIndex.find(blk.resumeVar);
              if (vit != lv.varToFieldIndex.end()) {
                doneFast.thenStmts.push_back(mkPropSetStmt(
                    mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                    "__slot_" + std::to_string(vit->second), vit->second,
                    subTpl.retType, mkLocal(initRes, subTpl.retType, blk.span), blk.span));
              }
            }
            doneFast.thenStmts.push_back(mkCoroGoto(blkLabel(blk.resumeBlock), blk.span));
            innerBody.push_back(std::move(doneFast));
            emitSubFieldCopyToParent(innerBody, subTpl, fmap, lv.signalMaskFieldIdx,
                                     frameParam, frameTypeName, blk.span);
          }
        }
        if (!didDelegate) {
          emitWaitHeaderWrites(innerBody, blk.waitExpr.get(), frameParam, frameTypeName,
                               lv.signalMaskFieldIdx, blk.stateId, blk.span);
        }
        if (lv.hasOwnEnv && lv.ownEnvFieldIdx >= 0) {
          auto saveE = std::make_unique<HirExpr>();
          saveE->kind = "coro_env_save";
          saveE->type = kCoroEnvRefTypeName;
          saveE->span = blk.span;
          innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                            kCoroOwnEnvSlotName, lv.ownEnvFieldIdx, kCoroEnvRefTypeName,
                                            std::move(saveE), blk.span));
        }
        // GC liveness hygiene: null every RefSlot not live across suspend point `k`.
        if (blk.stateId < lv.deadRefFieldIndicesAtSuspend.size()) {
          for (int32_t deadIdx : lv.deadRefFieldIndicesAtSuspend[blk.stateId]) {
            innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                              "__dead_ref_" + std::to_string(deadIdx), deadIdx,
                                              "unknown", mkNull(blk.span), blk.span));
          }
        }
        uint8_t baseFlags = static_cast<uint8_t>(
            (lv.refSlotCount > 0 ? kCoroFlagHasRefSlots : 0) |
            (lv.hasSignalMask ? kCoroFlagHasSignalMask : 0));
        innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                          "coroFlags", kCoroFieldFlags, "u8", mkU32(baseFlags, blk.span), blk.span));
        innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                          "state", kCoroFieldState, "u16", mkU32(blk.stateId, blk.span), blk.span));
        innerBody.push_back(mkReturn(rT == "void" ? mkBool(false, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
        break;
      }
      case CoroTermKind::Return: {
        // Bug 3 fix: evaluate `valueExpr` FIRST (while all RefSlots are live),
        // then run `finallyChain` (while RefSlots are still live), then null RefSlots, set COMPLETED, return!
        rewritePersistentVarsInExpr(blk.valueExpr, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        const std::string retTmp = "__coro_ret_" + std::to_string(blk.id);
        if (rT != "void") {
          innerBody.push_back(mkVar(retTmp, rT, false,
                                    blk.valueExpr ? std::move(blk.valueExpr) : mkDefaultVal(rT, blk.span),
                                    blk.span));
        }
        if (!blk.finallyChain.empty()) {
          innerBody.push_back(mkPropSetStmt(
              mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
              "coroFlags", kCoroFieldFlags, "u8", mkU32(kCoroFlagInFinally, blk.span), blk.span));
          for (size_t fi = blk.finallyChain.size(); fi-- > 0;) {
            emitSetExcStateStmt(innerBody, lv, frameParam, frameTypeName,
                                static_cast<int32_t>(blk.finallyChain[fi].outerTryId), blk.span);
            auto finStmts = cloneSL(blk.finallyChain[fi].stmts);
            rewritePersistentVarsInStmts(finStmts, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
            for (auto &fs : finStmts) innerBody.push_back(std::move(fs));
          }
        }
        emitNullAllRefSlots(innerBody, lv, frameParam, frameTypeName, blk.span);
        innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                          "state", kCoroFieldState, "u16", mkU32(kCoroStateCompleted, blk.span), blk.span));
        innerBody.push_back(mkReturn(rT == "void" ? mkBool(true, blk.span) : mkLocal(retTmp, rT, blk.span), blk.span));
        break;
      }
      case CoroTermKind::Throw: {
        // Bug 3 fix: evaluate `valueExpr` FIRST before nulling RefSlots!
        rewritePersistentVarsInExpr(blk.valueExpr, lv.varToFieldIndex, frameTypeName, cfg.varTypes, frameParam);
        const std::string thTmp = "__coro_throw_" + std::to_string(blk.id);
        innerBody.push_back(mkVar(thTmp, "unknown", false,
                                  blk.valueExpr ? std::move(blk.valueExpr) : mkUndef(blk.span),
                                  blk.span));
        if (!useExcTrampoline) {
          emitNullAllRefSlots(innerBody, lv, frameParam, frameTypeName, blk.span);
          innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                            "state", kCoroFieldState, "u16", mkU32(kCoroStateFaulted, blk.span), blk.span));
        }
        HirStmt ts; ts.kind = "throw"; ts.expr = mkLocal(thTmp, "unknown", blk.span); ts.span = blk.span;
        innerBody.push_back(std::move(ts));
        break;
      }
      case CoroTermKind::None:
        emitNullAllRefSlots(innerBody, lv, frameParam, frameTypeName, blk.span);
        innerBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
                                          "state", kCoroFieldState, "u16", mkU32(kCoroStateCompleted, blk.span), blk.span));
        innerBody.push_back(mkReturn(rT == "void" ? mkBool(true, blk.span) : mkDefaultVal(rT, blk.span), blk.span));
        break;
      }
    }

    if (useExcTrampoline) {
      sb.push_back(mkVar("__coro_pending_exc", "unknown", true, mkUndef(sp), sp));
      sb.push_back(mkVar("__coro_is_throwing", "bool", true, mkBool(false, sp), sp));
      sb.push_back(mkCoroLabel("coro_trampoline", sp));
      HirStmt tw;
      tw.kind = "try";
      tw.hasCatch = true;
      tw.catchVar = "__coro_exc";
      tw.catchType = "unknown";
      tw.span = sp;
      tw.body = std::move(innerBody);
      tw.catchBody.push_back(mkVar("__coro_ces", "i32", false,
          mkPropGet(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                    kCoroExcStateSlotName, lv.excStateFieldIdx, "i32", sp), sp));
      {
        HirStmt unc; unc.kind = "if";
        unc.cond = mkBin("===", "bool", mkLocal("__coro_ces", "i32", sp), mkI32(0, sp), sp);
        emitNullAllRefSlots(unc.thenStmts, lv, frameParam, frameTypeName, sp);
        unc.thenStmts.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                              "state", kCoroFieldState, "u16", mkU32(kCoroStateFaulted, sp), sp));
        HirStmt rt; rt.kind = "throw"; rt.expr = mkLocal("__coro_exc", "unknown", sp); rt.span = sp;
        unc.thenStmts.push_back(std::move(rt));
        tw.catchBody.push_back(std::move(unc));
      }
      tw.catchBody.push_back(mkAssign("__coro_pending_exc", "unknown", mkLocal("__coro_exc", "unknown", sp), sp));
      tw.catchBody.push_back(mkAssign("__coro_is_throwing", "bool", mkBool(true, sp), sp));
      {
        HirStmt ft; ft.kind = "fuel_tick"; ft.span = sp;
        tw.catchBody.push_back(std::move(ft));
      }
      tw.catchBody.push_back(mkCoroGoto("coro_trampoline", sp));
      sb.push_back(std::move(tw));
    } else if (!isVal) {
      // Always guard Form A step bodies so uncaught managed exceptions null RefSlots,
      // transition frame.state to STATE_FAULTED (65535), and rethrow (next resume traps 13).
      HirStmt tw;
      tw.kind = "try";
      tw.hasCatch = true;
      tw.catchVar = "__coro_exc";
      tw.catchType = "unknown";
      tw.span = sp;
      tw.body = std::move(innerBody);
      emitNullAllRefSlots(tw.catchBody, lv, frameParam, frameTypeName, sp);
      tw.catchBody.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                                           "state", kCoroFieldState, "u16",
                                           mkU32(kCoroStateFaulted, sp), sp));
      HirStmt rt;
      rt.kind = "throw";
      rt.expr = mkLocal("__coro_exc", "unknown", sp);
      rt.span = sp;
      tw.catchBody.push_back(std::move(rt));
      sb.push_back(std::move(tw));
    } else {
      for (auto &s : innerBody) sb.push_back(std::move(s));
    }

    if (isVal) {
      FormBInlineTemplate tpl;
      tpl.fnId = fn.id;
      tpl.frameTypeId = frameTypeId;
      tpl.frameTypeName = frameTypeName;
      tpl.frameParam = frameParam;
      tpl.inputParam = inputParam;
      tpl.actionParam = actionParam;
      tpl.inputType = inputTy;
      tpl.retType = stepRetTy;
      tpl.isVoidRet = (rT == "void");
      tpl.hasSignalMask = lv.hasSignalMask;
      tpl.signalMaskFieldIdx = lv.signalMaskFieldIdx;
      tpl.fields.reserve(ftd.fields.size());
      for (const auto &f : ftd.fields) {
        tpl.fields.push_back({f.name, f.type, f.index, f.readonly, f.optional, f.isStatic, nullptr});
      }
      for (const auto &p : fn.params) {
        if (p.captured) continue;
        auto pit = lv.varToFieldIndex.find(p.name);
        if (pit != lv.varToFieldIndex.end()) tpl.paramFieldIdx[p.name] = pit->second;
      }
      tpl.stepBody = cloneSL(stepFn.body);
      formBTemplates[fn.id] = std::move(tpl);
    }

    synthesizedTypes.push_back(std::move(ftd));
    synthesizedFns.push_back(std::move(stepFn));

    // Step 5a-bis: Synthesize wrap-safe `__coro_tick_<name>(frame, currentTick, input)`.
    int32_t subFrameFieldIdx = -1;
    std::vector<FormASubDelegateInfo> subDelegates;
    if (!isVal && cfg.hasDelegate) {
      const std::string subFieldName = std::string(kCoroSubFramePrefix) + "0";
      for (const auto &sl : lv.slots) {
        if (sl.fieldName == subFieldName) { subFrameFieldIdx = sl.fieldIndex; break; }
      }
      for (const auto &blk : cfg.blocks) {
        if (blk.term != CoroTermKind::Suspend || !blk.isDelegate) continue;
        FormASubDelegateInfo di;
        di.stateId = blk.stateId;
        if (!blk.subCoroFnId.empty()) {
          di.subTickFnId = "coro_tick:" + blk.subCoroFnId;
          std::string subInTy;
          bool subVoid = false;
          lookupSubCoroSig(blk.subCoroFnId, di.subRetTy, subInTy, subVoid);
        } else {
          di.subTickFnId = "coro_dyn_tick";
          di.subRetTy = "unknown";
        }
        if (!blk.resumeVar.empty()) {
          auto vit = lv.varToFieldIndex.find(blk.resumeVar);
          if (vit != lv.varToFieldIndex.end()) di.resumeVarFieldIdx = vit->second;
        }
        subDelegates.push_back(std::move(di));
      }
    }
    synthesizedFns.push_back(buildCoroTickWrapper(
        fn, stepId, frameParam, frameTypeName, inputParam, inputTy,
        rT, stepRetTy, lv.hasSignalMask, lv.signalMaskFieldIdx,
        subFrameFieldIdx, subDelegates));

    // Step 5b: Rewrite original coroutine factory function `fn` into zero-body-exec frame constructor!
    fn.isGenerator = false;
    fn.returnType = frameTypeName;
    fn.body.clear();
    const std::string fVar = "__coro_new_frame";
    auto allocFrame = std::make_unique<HirExpr>();
    allocFrame->kind = "new";
    allocFrame->type = frameTypeName;
    allocFrame->ownerType = frameTypeName;
    allocFrame->span = sp;
    fn.body.push_back(mkVar(fVar, frameTypeName, false, std::move(allocFrame), sp));
    uint8_t initFlags = static_cast<uint8_t>(
        (lv.refSlotCount > 0 ? kCoroFlagHasRefSlots : 0) |
        (lv.hasSignalMask ? kCoroFlagHasSignalMask : 0));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "state", kCoroFieldState, "u16", mkU32(kCoroStateCreated, sp), sp));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "waitKind", kCoroFieldWaitKind, "u8", mkU32(kCoroWaitNextTick, sp), sp));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "coroFlags", kCoroFieldFlags, "u8", mkU32(initFlags, sp), sp));
    fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                    "wakeParam", kCoroFieldWakeParam, "u32", mkU32(0, sp), sp));
    emitSetExcStateStmt(fn.body, lv, fVar, frameTypeName, 0, sp);
    if (lv.hasOwnEnv && lv.ownEnvFieldIdx >= 0) {
      auto saveE = std::make_unique<HirExpr>();
      saveE->kind = "coro_env_save";
      saveE->type = kCoroEnvRefTypeName;
      saveE->span = sp;
      fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                      kCoroOwnEnvSlotName, lv.ownEnvFieldIdx, kCoroEnvRefTypeName,
                                      std::move(saveE), sp));
    }
    for (const auto &p : fn.params) {
      if (p.captured) continue;
      auto pit = lv.varToFieldIndex.find(p.name);
      if (pit != lv.varToFieldIndex.end()) {
        fn.body.push_back(mkPropSetStmt(mkLocal(fVar, frameTypeName, sp), frameTypeName,
                                        "__slot_" + std::to_string(pit->second), pit->second,
                                        p.type, mkLocal(p.name, p.type, p.span), p.span));
      }
    }
    fn.body.push_back(mkReturn(mkLocal(fVar, frameTypeName, sp), sp));
    fn.directCalls.clear();
    return true;
  }
};

} // namespace

bool lowerCoroutinesInProgram(HirProgram &prog, VerifiedEffects &effects,
                              CoroModuleInfo &outInfo, std::string &errorOut) {
  outInfo = CoroModuleInfo{};
  if (!programHasCoroutines(prog)) return true;

  ensureHelperTypes(prog);
  CoroLowerState st{prog, outInfo};
  for (const auto &td : prog.types) {
    if (td.numericTypeId >= st.nextTypeId) st.nextTypeId = td.numericTypeId + 1;
  }

  // Pre-record original signatures & stepFnIds for ALL coroutines so forward/cross `yield*` works.
  std::vector<size_t> formB, formA;
  std::set<std::string> formBSet;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &fn = prog.functions[i];
    if (!isCoroutineFn(fn)) continue;
    st.origReturnTypeByFnId[fn.id] = fn.returnType;
    outInfo.stepFnIdByCoroFnId[fn.id] = "coro_step:" + fn.id;
    outInfo.frameTypeIdByCoroFnId[fn.id] = "coro_frame:" + fn.id;
    outInfo.coroFnIds.insert(fn.id);
    if (isValueCoroutineFn(fn)) formBSet.insert(fn.id);
    else formA.push_back(i);
  }

  // Desugar nested Form B combinators (e.g. `yield* race(all(a(x), b(y)), c(z))`)
  // into private inlineable `@coroutine @component` wrapper functions bottom-up.
  {
    std::vector<HirFunction> nestedWrappers;
    uint32_t wrapSeq = 0;
    auto isCombCall = [](const HirExpr *e) {
      return e && e->kind == "call" &&
             (e->target == "builtin:coro_all" || e->target == "builtin:coro_race");
    };
    std::function<void(std::unique_ptr<HirExpr> &, const std::string &, const std::string &)> desugarCombArg =
        [&](std::unique_ptr<HirExpr> &arg, const std::string &yT, const std::string &nT) {
          if (!isCombCall(arg.get())) return;
          for (auto &subArg : arg->args) desugarCombArg(subArg, yT, nT);

          const bool isRace = (arg->target == "builtin:coro_race");
          const HirSpan sp = arg->span;
          std::string wfRet = "void";
          if (isRace && !arg->args.empty() && arg->args[0] && arg->args[0]->kind == "call") {
            std::string sy, sr, sn;
            auto oit = st.origReturnTypeByFnId.find(arg->args[0]->target);
            if (oit != st.origReturnTypeByFnId.end()) {
              parseCoroTypeArgs(stripNullish(oit->second), sy, sr, sn);
              if (!sr.empty()) wfRet = sr;
            }
          }

          HirFunction wf;
          const uint32_t wid = wrapSeq++;
          wf.id = "coro_comb_wrap:" + std::to_string(wid);
          wf.name = "__coro_comb_wrap_" + std::to_string(wid);
          wf.kind = "function";
          wf.isGenerator = true;
          wf.markers = {"coroutine", "component"};
          wf.returnType = "Coro<" + (yT.empty() ? "YieldWait" : yT) + "," + wfRet + "," +
                          (nT.empty() ? "void" : nT) + ">";
          wf.span = sp;

          std::vector<std::unique_ptr<HirExpr>> outerArgs;
          for (auto &subArg : arg->args) {
            if (!subArg || subArg->kind != "call") continue;
            const HirFunction *callee = prog.findFunction(subArg->target);
            if (!callee) {
              for (const auto &nw : nestedWrappers) {
                if (nw.id == subArg->target) { callee = &nw; break; }
              }
            }
            for (size_t ai = 0; ai < subArg->args.size(); ++ai) {
              auto &ea = subArg->args[ai];
              if (!ea) continue;
              std::string pty = ea->type;
              if (callee && ai < callee->params.size() && !callee->params[ai].type.empty()) {
                pty = callee->params[ai].type;
              }
              if (pty.empty()) pty = "i32";
              std::string pname = "__np_" + std::to_string(wf.params.size());
              wf.params.push_back({pname, pty, false, false, -1, nullptr});
              outerArgs.push_back(std::move(ea));
              ea = mkLocal(pname, pty, sp);
            }
          }

          auto yExpr = std::make_unique<HirExpr>();
          yExpr->kind = "yield";
          yExpr->delegate = true;
          yExpr->type = wfRet;
          yExpr->left = std::move(arg);
          yExpr->span = sp;
          if (wfRet != "void") {
            wf.body.push_back(mkReturn(std::move(yExpr), sp));
          } else {
            HirStmt ys;
            ys.kind = "expr";
            ys.expr = std::move(yExpr);
            ys.span = sp;
            wf.body.push_back(std::move(ys));
            wf.body.push_back(mkReturn(nullptr, sp));
          }

          std::string wfId = wf.id;
          std::string wfName = wf.name;
          std::string wfFullRet = wf.returnType;
          st.origReturnTypeByFnId[wfId] = wfFullRet;
          outInfo.stepFnIdByCoroFnId[wfId] = "coro_step:" + wfId;
          outInfo.frameTypeIdByCoroFnId[wfId] = "coro_frame:" + wfId;
          outInfo.coroFnIds.insert(wfId);
          formBSet.insert(wfId);
          effects.transitiveEffectsByFn[wfId] = {};
          nestedWrappers.push_back(std::move(wf));

          arg = mkCall(wfId, wfName, wfFullRet, std::move(outerArgs), sp);
        };
    const size_t origCount = prog.functions.size();
    for (size_t i = 0; i < origCount; ++i) {
      auto &fn = prog.functions[i];
      if (!isCoroutineFn(fn) || !isValueCoroutineFn(fn)) continue;
      std::string yT, rT, nT;
      parseCoroTypeArgs(stripNullish(fn.returnType), yT, rT, nT);
      std::function<void(HirExpr *)> walkE = [&](HirExpr *e) {
        if (!e) return;
        if (e->kind == "yield" && e->delegate && isCombCall(e->left.get())) {
          for (auto &br : e->left->args) desugarCombArg(br, yT, nT);
          return;
        }
        walkE(e->left.get()); walkE(e->right.get()); walkE(e->cond.get());
        walkE(e->thenExpr.get()); walkE(e->elseExpr.get()); walkE(e->receiver.get());
        for (auto &a : e->args) walkE(a.get());
        for (auto &p : e->props) walkE(p.value.get());
      };
      std::function<void(HirStmt &)> walkS = [&](HirStmt &s) {
        walkE(s.expr.get()); walkE(s.cond.get()); walkE(s.update.get());
        if (s.init) walkS(*s.init);
        for (auto &x : s.thenStmts) walkS(x);
        for (auto &x : s.elseStmts) walkS(x);
        for (auto &x : s.body) walkS(x);
        for (auto &c : s.cases) { walkE(c.test.get()); for (auto &x : c.body) walkS(x); }
        for (auto &x : s.catchBody) walkS(x);
        for (auto &x : s.finallyBody) walkS(x);
      };
      for (auto &s : fn.body) walkS(s);
    }
    if (!nestedWrappers.empty()) {
      for (auto &wf : nestedWrappers) prog.functions.push_back(std::move(wf));
      prog.buildIndexes();
    }
  }

  // Topologically order Form B coroutines (callee before caller) so inline delegate subframes know child layout.
  std::set<std::string> visitedB;
  std::function<void(size_t)> topoB = [&](size_t idx) {
    const auto &fn = prog.functions[idx];
    if (!visitedB.insert(fn.id).second) return;
    std::function<void(const HirExpr *)> scanE = [&](const HirExpr *e) {
      if (!e) return;
      if (e->kind == "yield" && e->delegate && e->left && e->left->kind == "call") {
        if (e->left->target == "builtin:coro_all" || e->left->target == "builtin:coro_race") {
          for (const auto &a : e->left->args) {
            if (a && a->kind == "call" && formBSet.count(a->target)) {
              auto it = prog.fnIndexById.find(a->target);
              if (it != prog.fnIndexById.end()) topoB(it->second);
            }
          }
        } else if (formBSet.count(e->left->target)) {
          auto it = prog.fnIndexById.find(e->left->target);
          if (it != prog.fnIndexById.end()) topoB(it->second);
        }
      }
      scanE(e->left.get()); scanE(e->right.get()); scanE(e->cond.get());
      scanE(e->thenExpr.get()); scanE(e->elseExpr.get()); scanE(e->receiver.get());
      for (const auto &a : e->args) scanE(a.get());
      for (const auto &p : e->props) scanE(p.value.get());
    };
    std::function<void(const HirStmt &)> scanS = [&](const HirStmt &s) {
      scanE(s.expr.get()); scanE(s.cond.get()); scanE(s.update.get());
      if (s.init) scanS(*s.init);
      for (const auto &x : s.thenStmts) scanS(x);
      for (const auto &x : s.elseStmts) scanS(x);
      for (const auto &x : s.body) scanS(x);
      for (const auto &c : s.cases) { scanE(c.test.get()); for (const auto &x : c.body) scanS(x); }
      for (const auto &x : s.catchBody) scanS(x);
      for (const auto &x : s.finallyBody) scanS(x);
    };
    for (const auto &s : fn.body) scanS(s);
    formB.push_back(idx);
  };
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    if (isCoroutineFn(prog.functions[i]) && isValueCoroutineFn(prog.functions[i])) topoB(i);
  }
  for (size_t idx : formB) {
    if (!st.lowerOneCoroutine(prog.functions[idx], errorOut)) return false;
  }
  for (size_t idx : formA) {
    if (!st.lowerOneCoroutine(prog.functions[idx], errorOut)) return false;
  }

  buildCoroDynDispatcher(outInfo, st.synthesizedTypes, st.synthesizedFns);

  for (auto &td : st.synthesizedTypes) prog.types.push_back(std::move(td));
  for (auto &fn : st.synthesizedFns) {
    effects.transitiveEffectsByFn[fn.id] = {};
    prog.functions.push_back(std::move(fn));
  }
  prog.buildIndexes();

  rewriteCoroCallSitesInProgram(prog, outInfo, st.formBTemplates);

  std::sort(outInfo.coroutines.begin(), outInfo.coroutines.end(),
            [](const CoroReflectionMeta &a, const CoroReflectionMeta &b) {
              return a.stepFnId < b.stepFnId;
            });
  outInfo.byFnId.clear();
  outInfo.byStepFnId.clear();
  for (size_t i = 0; i < outInfo.coroutines.size(); ++i) {
    outInfo.byFnId[outInfo.coroutines[i].fnId] = i;
    outInfo.byStepFnId[outInfo.coroutines[i].stepFnId] = i;
  }
  return true;
}

} // namespace tsfg::unified
