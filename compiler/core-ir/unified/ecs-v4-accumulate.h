// SPDX-License-Identifier: MIT
// Wave P4-4 ECS v4 `Accumulate<C>` verification, `.tmeta 1.6.0` `accumulateQueries`
// canonical metadata extraction, and zero-new-opcode lowering onto `__tsfg_p4_acc_*`.
#pragma once

#include "../unified-hir.h"
#include "llvm/Support/JSON.h"
#include <string>
#include <vector>

namespace tsfg::unified {

struct AccumulateQueryMeta {
  std::string systemName;
  std::string compName;
  std::string fieldName;
  std::string opKind; // add | and | max | min | mul | or | sub | xor
};

struct EcsV4AccumulateInfo {
  std::vector<AccumulateQueryMeta> queries;
  bool empty() const { return queries.empty(); }
};

// Fast check so modules without Accumulate<C> skip all passes cleanly.
bool programHasEcsV4Accumulate(const HirProgram &prog);

// Validate Accumulate<C> parameters and ops, populate canonical sorted `outInfo.queries`
// matching `contracts/tmeta.schema.json` 1.6.0 `accumulateQueryLayout`, and lower
// `acc.<op>(entity, delta)` calls onto frozen `OP_CALL_HOST` (`extern:__tsfg_p4_acc_*`).
bool verifyAndLowerEcsV4Accumulate(HirProgram &prog,
                                   EcsV4AccumulateInfo &outInfo,
                                   std::vector<HirDiagnostic> &diags);

// Emit canonical sorted `accumulateQueries` JSON array for `.tmeta 1.6.0`.
llvm::json::Array buildAccumulateQueriesJson(const EcsV4AccumulateInfo &info);

} // namespace tsfg::unified
