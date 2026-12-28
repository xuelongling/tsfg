// SPDX-License-Identifier: MIT
// Wave P4-4 Form B (`@coroutine @component`) Structured Concurrency Combinators
// (`yield* all(...)` / `yield* race(...)`): compile-time statically unrolled inline
// side-by-side child state slots (`0` heap allocs, `0` new opcodes `0..195`),
// lexical stepping, and reverse-lexical `ACTION_CANCEL` cleanup chains on unfinished siblings.
#pragma once

#include "../unified-hir.h"
#include "coro-liveness.h"
#include "coro-lower-calls.h"
#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace tsfg::unified::coro_detail {

struct CombinatorSlotLayout {
  // Per-branch field index maps (branch i -> { childFieldIdx -> parentFieldIdx }).
  std::vector<std::map<int32_t, int32_t>> branchFieldMaps;
  // Metadata entries describing inline combinator slots for `.tmeta 1.6.0` `coroutines`.
  std::vector<CoroLiveSlotMeta> reflectionSlots;
};

// Attach side-by-side non-overlapping inline state slots onto parent Form B `HirTypeDecl`
// for every branch of a `yield* all(...)` or `yield* race(...)` suspend state `stateId`.
void attachCombinatorInlineSlots(
    uint16_t stateId,
    llvm::StringRef combKind,
    const std::vector<std::string> &subFnIds,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const HirProgram &prog,
    HirTypeDecl &ftd,
    CombinatorSlotLayout &outLayout);

// Emit initial entry lowering for `yield* all(...)` / `yield* race(...)`:
// zeroes all branch headers, copies branch args into inline slots, steps branches
// in lexical order, cancels unfinished siblings in reverse lexical order on `race` win,
// and jumps to `resumeLabel` if resolved synchronously or falls through to suspend.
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
    std::vector<HirStmt> &out);

// Emit resume lowering for suspended `yield* all(...)` / `yield* race(...)`:
// steps unfinished branches in lexical order; on `race` win cancels all unfinished
// siblings in strict reverse lexical order (`k-1` down to `0`).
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
    std::vector<HirStmt> &out);

// Emit `ACTION_CANCEL` lowering for suspended `yield* all(...)` / `yield* race(...)`:
// cancels every unfinished branch in strict reverse lexical order (`k-1` down to `0`).
void emitCombinatorCancel(
    const CoroCfgBlock &blk,
    const std::map<std::string, FormBInlineTemplate> &formBTemplates,
    const CombinatorSlotLayout &layout,
    const std::string &frameParam,
    const std::string &frameTypeName,
    std::vector<HirStmt> &out);

} // namespace tsfg::unified::coro_detail
