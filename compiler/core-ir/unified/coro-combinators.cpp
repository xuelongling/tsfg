// SPDX-License-Identifier: MIT
#include "coro-combinators.h"
#include "coro-lower-cfg.h"

namespace tsfg::unified::coro_detail {

namespace {

std::pair<CoroFieldGetFn, CoroFieldSetFn> makeBranchAccessors(
    const std::string &frameParam,
    const std::string &frameTypeName,
    const std::map<int32_t, int32_t> &fmap) {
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
}

uint64_t alignUpU64(uint64_t v, uint64_t a) {
  if (a <= 1) return v;
  const uint64_t r = v % a;
  return r == 0 ? v : v + (a - r);
}

void emitCancelUnfinishedSiblingsReverse(
    uint16_t stateId,
    const std::string &tag,
    const std::vector<std::string> &subFnIds,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const CombinatorSlotLayout &layout,
    const std::string &frameParam,
    const std::string &frameTypeName,
    const std::string &skipWinnerVar, // empty => cancel ALL unfinished branches
    const HirSpan &sp,
    std::vector<HirStmt> &out) {
  // Strict reverse lexical order: branch k-1 down to 0!
  for (size_t j = subFnIds.size(); j-- > 0;) {
    auto tit = formBTemplates.find(subFnIds[j]);
    if (tit == formBTemplates.end() || j >= layout.branchFieldMaps.size()) continue;
    const auto &subTpl = tit->second;
    auto [sg, ss] = makeBranchAccessors(frameParam, frameTypeName, layout.branchFieldMaps[j]);
    auto subState = mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp);
    auto started = mkBin(">", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                         mkU32(kCoroStateCreated, sp), sp);
    auto unfinished = mkBin("<", "bool", std::move(subState), mkU32(kCoroStateCancelled, sp), sp);
    auto needCancel = mkBin("&&", "bool", std::move(started), std::move(unfinished), sp);
    std::unique_ptr<HirExpr> cond = std::move(needCancel);
    if (!skipWinnerVar.empty()) {
      auto notWin = mkBin("!==", "bool", mkLocal(skipWinnerVar, "i32", sp),
                          mkI32(static_cast<int32_t>(j), sp), sp);
      cond = mkBin("&&", "bool", std::move(notWin), std::move(cond), sp);
    }
    HirStmt cIf;
    cIf.kind = "if";
    cIf.cond = std::move(cond);
    cIf.span = sp;
    std::string pfx = "cb_" + tag + "_s" + std::to_string(stateId) + "_b" + std::to_string(j) + "_";
    std::string retTmp = "__coro_cb_can_" + tag + "_" + std::to_string(stateId) + "_" + std::to_string(j);
    emitInlineFormBStep(subTpl, pfx, retTmp, true, sg, ss,
                        mkDefaultVal(subTpl.inputType, sp),
                        kCoroActionCancel, sp, cIf.thenStmts);
    out.push_back(std::move(cIf));
  }
}

void emitStoreWinnerResult(
    const CoroCfgBlock &blk,
    const CoroLivenessResult &lv,
    const std::string &frameParam,
    const std::string &frameTypeName,
    const std::string &resVar,
    const std::string &resType,
    std::vector<HirStmt> &out) {
  if (blk.resumeVar.empty()) return;
  auto vit = lv.varToFieldIndex.find(blk.resumeVar);
  if (vit == lv.varToFieldIndex.end()) return;
  out.push_back(mkPropSetStmt(
      mkLocal(frameParam, frameTypeName, blk.span), frameTypeName,
      "__slot_" + std::to_string(vit->second), vit->second,
      resType, mkLocal(resVar, resType, blk.span), blk.span));
}

} // namespace

void attachCombinatorInlineSlots(
    uint16_t stateId,
    llvm::StringRef combKind,
    const std::vector<std::string> &subFnIds,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const HirProgram &prog,
    HirTypeDecl &ftd,
    CombinatorSlotLayout &outLayout) {
  outLayout = CombinatorSlotLayout{};
  outLayout.branchFieldMaps.resize(subFnIds.size());

  // Compute approximate byte offset cursor from existing fields on parent frame.
  uint64_t offsetCursor = 0;
  for (const auto &ef : ftd.fields) {
    CoroTypeMetrics m = coroComputeTypeMetrics(ef.type, prog);
    offsetCursor = alignUpU64(offsetCursor, m.align) + m.size;
  }

  for (size_t bi = 0; bi < subFnIds.size(); ++bi) {
    auto tit = formBTemplates.find(subFnIds[bi]);
    if (tit == formBTemplates.end()) continue;
    const auto &tpl = tit->second;
    auto &fmap = outLayout.branchFieldMaps[bi];
    const std::string prefix = "__coro_comb_" + combKind.str() + "_s" + std::to_string(stateId) +
                               "_b" + std::to_string(bi) + "_";

    for (const auto &cf : tpl.fields) {
      int32_t pi = static_cast<int32_t>(ftd.fields.size());
      std::string fname = prefix + cf.name;
      CoroTypeMetrics m = coroComputeTypeMetrics(cf.type, prog);
      offsetCursor = alignUpU64(offsetCursor, m.align);
      ftd.fields.push_back({fname, cf.type, pi, false, false, false, nullptr});
      fmap[cf.index] = pi;
      outLayout.reflectionSlots.push_back({fname, cf.type, offsetCursor});
      offsetCursor += m.size;
    }
  }
}

void emitCombinatorInitialEntry(
    const CoroCfgBlock &blk,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const CombinatorSlotLayout &layout,
    const HirProgram &prog,
    const CoroLivenessResult &lv,
    const std::string &frameParam,
    const std::string &frameTypeName,
    const std::string &inputType,
    const std::string &resumeLabel,
    std::vector<HirStmt> &out) {
  const HirSpan sp = blk.span;
  const bool isRace = (blk.combinatorKind == "race");
  const std::string sStr = std::to_string(blk.stateId);

  // 1. Initialize every inline child header to STATE_CREATED and copy arguments into its slots.
  for (size_t bi = 0; bi < blk.combinatorSubFnIds.size(); ++bi) {
    auto tit = formBTemplates.find(blk.combinatorSubFnIds[bi]);
    if (tit == formBTemplates.end() || bi >= layout.branchFieldMaps.size()) continue;
    const auto &subTpl = tit->second;
    auto [sg, ss] = makeBranchAccessors(frameParam, frameTypeName, layout.branchFieldMaps[bi]);
    out.push_back(ss(kCoroFieldState, "u16", mkU32(kCoroStateCreated, sp), sp));
    out.push_back(ss(kCoroFieldWaitKind, "u8", mkU32(kCoroWaitNextTick, sp), sp));
    out.push_back(ss(kCoroFieldFlags, "u8", mkU32(0, sp), sp));
    out.push_back(ss(kCoroFieldWakeParam, "u32", mkU32(0, sp), sp));
    if (const HirFunction *subOrig = prog.findFunction(blk.combinatorSubFnIds[bi]);
        subOrig && bi < blk.combinatorCallExprs.size() &&
        blk.combinatorCallExprs[bi] && blk.combinatorCallExprs[bi]->kind == "call") {
      auto &callArgs = blk.combinatorCallExprs[bi]->args;
      size_t ap = 0;
      for (const auto &p : subOrig->params) {
        if (p.captured) continue;
        auto argE = ap < callArgs.size() ? cloneE(callArgs[ap].get()) : mkDefaultVal(p.type, sp);
        ++ap;
        auto pit = subTpl.paramFieldIdx.find(p.name);
        if (pit != subTpl.paramFieldIdx.end()) {
          out.push_back(ss(pit->second, p.type, std::move(argE), sp));
        }
      }
    }
  }

  // 2. Step branches in lexical order 0..k-1.
  if (isRace) {
    std::string wonVar = "__coro_race_won_i_" + sStr;
    std::string winIdxVar = "__coro_race_win_i_" + sStr;
    out.push_back(mkVar(wonVar, "bool", true, mkBool(false, sp), sp));
    out.push_back(mkVar(winIdxVar, "i32", true, mkI32(-1, sp), sp));

    for (size_t bi = 0; bi < blk.combinatorSubFnIds.size(); ++bi) {
      auto tit = formBTemplates.find(blk.combinatorSubFnIds[bi]);
      if (tit == formBTemplates.end() || bi >= layout.branchFieldMaps.size()) continue;
      const auto &subTpl = tit->second;
      auto [sg, ss] = makeBranchAccessors(frameParam, frameTypeName, layout.branchFieldMaps[bi]);

      HirStmt stepIf;
      stepIf.kind = "if";
      auto notWon = std::make_unique<HirExpr>();
      notWon->kind = "unary"; notWon->op = "!"; notWon->type = "bool";
      notWon->left = mkLocal(wonVar, "bool", sp); notWon->span = sp;
      stepIf.cond = std::move(notWon);
      stepIf.span = sp;

      std::string pfx = "cb_ini_s" + sStr + "_b" + std::to_string(bi) + "_";
      std::string resVar = "__coro_cb_ir_" + sStr + "_" + std::to_string(bi);
      emitInlineFormBStep(subTpl, pfx, resVar, true, sg, ss,
                          mkDefaultVal(subTpl.inputType.empty() ? inputType : subTpl.inputType, sp),
                          kCoroActionResume, sp, stepIf.thenStmts);

      HirStmt finChk;
      finChk.kind = "if";
      finChk.cond = mkBin("===", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                          mkU32(kCoroStateCompleted, sp), sp);
      finChk.thenStmts.push_back(mkAssign(wonVar, "bool", mkBool(true, sp), sp));
      finChk.thenStmts.push_back(mkAssign(winIdxVar, "i32", mkI32(static_cast<int32_t>(bi), sp), sp));
      emitStoreWinnerResult(blk, lv, frameParam, frameTypeName, resVar, subTpl.retType, finChk.thenStmts);
      stepIf.thenStmts.push_back(std::move(finChk));
      out.push_back(std::move(stepIf));
    }

    HirStmt winDone;
    winDone.kind = "if";
    winDone.cond = mkLocal(wonVar, "bool", sp);
    emitCancelUnfinishedSiblingsReverse(blk.stateId, "race_ini", blk.combinatorSubFnIds,
                                        formBTemplates, layout, frameParam, frameTypeName,
                                        winIdxVar, sp, winDone.thenStmts);
    winDone.thenStmts.push_back(mkCoroGoto(resumeLabel, sp));
    out.push_back(std::move(winDone));
  } else {
    std::string allDoneVar = "__coro_all_done_i_" + sStr;
    out.push_back(mkVar(allDoneVar, "bool", true, mkBool(true, sp), sp));
    for (size_t bi = 0; bi < blk.combinatorSubFnIds.size(); ++bi) {
      auto tit = formBTemplates.find(blk.combinatorSubFnIds[bi]);
      if (tit == formBTemplates.end() || bi >= layout.branchFieldMaps.size()) continue;
      const auto &subTpl = tit->second;
      auto [sg, ss] = makeBranchAccessors(frameParam, frameTypeName, layout.branchFieldMaps[bi]);
      std::string pfx = "cb_ini_s" + sStr + "_b" + std::to_string(bi) + "_";
      std::string resVar = "__coro_cb_ir_" + sStr + "_" + std::to_string(bi);
      emitInlineFormBStep(subTpl, pfx, resVar, true, sg, ss,
                          mkDefaultVal(subTpl.inputType.empty() ? inputType : subTpl.inputType, sp),
                          kCoroActionResume, sp, out);
      HirStmt pendingChk;
      pendingChk.kind = "if";
      pendingChk.cond = mkBin("<", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                              mkU32(kCoroStateCancelled, sp), sp);
      pendingChk.thenStmts.push_back(mkAssign(allDoneVar, "bool", mkBool(false, sp), sp));
      out.push_back(std::move(pendingChk));
    }
    HirStmt doneGo;
    doneGo.kind = "if";
    doneGo.cond = mkLocal(allDoneVar, "bool", sp);
    doneGo.thenStmts.push_back(mkCoroGoto(resumeLabel, sp));
    out.push_back(std::move(doneGo));
  }

  // Suspend parent waiting for next tick.
  out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                              "waitKind", kCoroFieldWaitKind, "u8", mkU32(kCoroWaitNextTick, sp), sp));
  out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                              "wakeParam", kCoroFieldWakeParam, "u32", mkU32(0, sp), sp));
}

void emitCombinatorResume(
    const CoroCfgBlock &blk,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const CombinatorSlotLayout &layout,
    const CoroLivenessResult &lv,
    const std::string &frameParam,
    const std::string &frameTypeName,
    const std::string &inputParam,
    const std::string &inputType,
    const std::string &parentRetType,
    bool parentIsVoid,
    const std::string &resumeLabel,
    std::vector<HirStmt> &out) {
  const HirSpan sp = blk.span;
  const bool isRace = (blk.combinatorKind == "race");
  const std::string sStr = std::to_string(blk.stateId);

  if (isRace) {
    std::string wonVar = "__coro_race_won_r_" + sStr;
    std::string winIdxVar = "__coro_race_win_r_" + sStr;
    out.push_back(mkVar(wonVar, "bool", true, mkBool(false, sp), sp));
    out.push_back(mkVar(winIdxVar, "i32", true, mkI32(-1, sp), sp));

    for (size_t bi = 0; bi < blk.combinatorSubFnIds.size(); ++bi) {
      auto tit = formBTemplates.find(blk.combinatorSubFnIds[bi]);
      if (tit == formBTemplates.end() || bi >= layout.branchFieldMaps.size()) continue;
      const auto &subTpl = tit->second;
      auto [sg, ss] = makeBranchAccessors(frameParam, frameTypeName, layout.branchFieldMaps[bi]);

      auto notWon = std::make_unique<HirExpr>();
      notWon->kind = "unary"; notWon->op = "!"; notWon->type = "bool";
      notWon->left = mkLocal(wonVar, "bool", sp); notWon->span = sp;
      auto alive = mkBin("<", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                         mkU32(kCoroStateCancelled, sp), sp);
      HirStmt stepIf;
      stepIf.kind = "if";
      stepIf.cond = mkBin("&&", "bool", std::move(notWon), std::move(alive), sp);
      stepIf.span = sp;

      std::string pfx = "cb_res_s" + sStr + "_b" + std::to_string(bi) + "_";
      std::string resVar = "__coro_cb_rr_" + sStr + "_" + std::to_string(bi);
      emitInlineFormBStep(subTpl, pfx, resVar, true, sg, ss,
                          mkLocal(inputParam, inputType, sp),
                          kCoroActionResume, sp, stepIf.thenStmts);

      HirStmt finChk;
      finChk.kind = "if";
      finChk.cond = mkBin("===", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                          mkU32(kCoroStateCompleted, sp), sp);
      finChk.thenStmts.push_back(mkAssign(wonVar, "bool", mkBool(true, sp), sp));
      finChk.thenStmts.push_back(mkAssign(winIdxVar, "i32", mkI32(static_cast<int32_t>(bi), sp), sp));
      emitStoreWinnerResult(blk, lv, frameParam, frameTypeName, resVar, subTpl.retType, finChk.thenStmts);
      stepIf.thenStmts.push_back(std::move(finChk));
      out.push_back(std::move(stepIf));
    }

    HirStmt winDone;
    winDone.kind = "if";
    winDone.cond = mkLocal(wonVar, "bool", sp);
    emitCancelUnfinishedSiblingsReverse(blk.stateId, "race_res", blk.combinatorSubFnIds,
                                        formBTemplates, layout, frameParam, frameTypeName,
                                        winIdxVar, sp, winDone.thenStmts);
    winDone.thenStmts.push_back(mkCoroGoto(resumeLabel, sp));
    out.push_back(std::move(winDone));
  } else {
    std::string allDoneVar = "__coro_all_done_r_" + sStr;
    out.push_back(mkVar(allDoneVar, "bool", true, mkBool(true, sp), sp));

    for (size_t bi = 0; bi < blk.combinatorSubFnIds.size(); ++bi) {
      auto tit = formBTemplates.find(blk.combinatorSubFnIds[bi]);
      if (tit == formBTemplates.end() || bi >= layout.branchFieldMaps.size()) continue;
      const auto &subTpl = tit->second;
      auto [sg, ss] = makeBranchAccessors(frameParam, frameTypeName, layout.branchFieldMaps[bi]);

      HirStmt aliveIf;
      aliveIf.kind = "if";
      aliveIf.cond = mkBin("<", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                           mkU32(kCoroStateCancelled, sp), sp);
      aliveIf.span = sp;

      std::string pfx = "cb_res_s" + sStr + "_b" + std::to_string(bi) + "_";
      std::string resVar = "__coro_cb_rr_" + sStr + "_" + std::to_string(bi);
      emitInlineFormBStep(subTpl, pfx, resVar, true, sg, ss,
                          mkLocal(inputParam, inputType, sp),
                          kCoroActionResume, sp, aliveIf.thenStmts);

      HirStmt stillIf;
      stillIf.kind = "if";
      stillIf.cond = mkBin("<", "bool", mkConv("u32", "wrap", sg(kCoroFieldState, "u16", sp), sp),
                           mkU32(kCoroStateCancelled, sp), sp);
      stillIf.thenStmts.push_back(mkAssign(allDoneVar, "bool", mkBool(false, sp), sp));
      aliveIf.thenStmts.push_back(std::move(stillIf));
      out.push_back(std::move(aliveIf));
    }

    HirStmt doneGo;
    doneGo.kind = "if";
    doneGo.cond = mkLocal(allDoneVar, "bool", sp);
    doneGo.thenStmts.push_back(mkCoroGoto(resumeLabel, sp));
    out.push_back(std::move(doneGo));
  }

  // Still pending: stay suspended at `blk.stateId`.
  out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                              "waitKind", kCoroFieldWaitKind, "u8", mkU32(kCoroWaitNextTick, sp), sp));
  out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                              "wakeParam", kCoroFieldWakeParam, "u32", mkU32(0, sp), sp));
  out.push_back(mkPropSetStmt(mkLocal(frameParam, frameTypeName, sp), frameTypeName,
                              "state", kCoroFieldState, "u16", mkU32(blk.stateId, sp), sp));
  out.push_back(mkReturn(parentIsVoid ? mkBool(false, sp) : mkDefaultVal(parentRetType, sp), sp));
}

void emitCombinatorCancel(
    const CoroCfgBlock &blk,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const CombinatorSlotLayout &layout,
    const std::string &frameParam,
    const std::string &frameTypeName,
    std::vector<HirStmt> &out) {
  emitCancelUnfinishedSiblingsReverse(blk.stateId, "par_can", blk.combinatorSubFnIds,
                                      formBTemplates, layout, frameParam, frameTypeName,
                                      "", blk.span, out);
}

} // namespace tsfg::unified::coro_detail
