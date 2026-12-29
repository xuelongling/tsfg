// SPDX-License-Identifier: MIT
// Coroutine call-site lowering, CoroStep unwrapping, dynamic dispatcher synthesis,
// and zero-GC Form B scalarized step instantiation shared by coro-lower.
#pragma once

#include "../unified-hir.h"
#include "coro-liveness.h"
#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

namespace tsfg::unified::coro_detail {

struct FormBInlineTemplate {
  std::string fnId;
  std::string frameTypeId;
  std::string frameTypeName;
  std::string frameParam;
  std::string inputParam;
  std::string actionParam;
  std::string inputType;
  std::string retType;
  bool isVoidRet = false;
  bool hasSignalMask = false;
  int32_t signalMaskFieldIdx = -1;
  std::vector<HirField> fields;
  std::map<std::string, int32_t> paramFieldIdx;
  std::vector<HirStmt> stepBody;
};

using CoroFieldGetFn = std::function<std::unique_ptr<HirExpr>(
    int32_t fieldIdx, const std::string &fieldTy, const HirSpan &sp)>;
using CoroFieldSetFn = std::function<HirStmt(
    int32_t fieldIdx, const std::string &fieldTy,
    std::unique_ptr<HirExpr> val, const HirSpan &sp)>;

// Clone and instantiate a Form B step template against arbitrary field getter/setter callbacks.
// Used both for inline `yield*` subframes inside Form B callers and for zero-GC local SROA in callers.
void emitInlineFormBStep(const FormBInlineTemplate &tpl,
                         const std::string &prefix,
                         const std::string &retVar,
                         bool declareRetVar,
                         const CoroFieldGetFn &mkFieldGet,
                         const CoroFieldSetFn &mkFieldSet,
                         std::unique_ptr<HirExpr> inputExpr,
                         uint32_t actionVal,
                         const HirSpan &sp,
                         std::vector<HirStmt> &out);

// Emit inline wrap-safe wake check + Form B step + relative-to-target wakeParam update.
void emitInlineFormBTick(const FormBInlineTemplate &tpl,
                         const std::string &prefix,
                         const std::string &retVar,
                         const CoroFieldGetFn &mkFieldGet,
                         const CoroFieldSetFn &mkFieldSet,
                         std::unique_ptr<HirExpr> tickExpr,
                         std::unique_ptr<HirExpr> inputExpr,
                         const HirSpan &sp,
                         std::vector<HirStmt> &out);

struct FormASubDelegateInfo {
  uint16_t stateId = 0;
  std::string subTickFnId;
  std::string subRetTy;
  int32_t resumeVarFieldIdx = -1;
};

// Synthesize wrap-safe `__coro_tick_<name>(frame, currentTick, input)` for one coroutine.
HirFunction buildCoroTickWrapper(const HirFunction &fn,
                                 const std::string &stepId,
                                 const std::string &frameParam,
                                 const std::string &frameTypeName,
                                 const std::string &inputParam,
                                 const std::string &inputTy,
                                 const std::string &rT,
                                 const std::string &stepRetTy,
                                 bool hasSignalMask,
                                 int32_t signalMaskFieldIdx,
                                 int32_t subFrameFieldIdx,
                                 const std::vector<FormASubDelegateInfo> &subDelegates);

// Synthesize `__coro_dyn_step(frame, input, action)` and `__coro_dyn_tick(frame, currentTick, input)`
// covering all coroutine frame numericTypeIds.
void buildCoroDynDispatcher(CoroModuleInfo &info,
                            const std::vector<HirTypeDecl> &synthesizedTypes,
                            std::vector<HirFunction> &synthesizedFns);

// Rewrite `wait*`, `.state`, `.isDone`, `.stepRaw()`, `.tickIfReady()`, `.cancel()`, `stepCoro()`,
// chained `CoroStep<Y, R>` accesses, and non-escaping local Form B bindings across all functions
// (including lowered coroutine bodies so self-reentrancy calls hit the STATE_RUNNING trap).
void rewriteCoroCallSitesInProgram(
    HirProgram &prog,
    CoroModuleInfo &info,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates);

} // namespace tsfg::unified::coro_detail
