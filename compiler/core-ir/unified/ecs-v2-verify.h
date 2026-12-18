// SPDX-License-Identifier: MIT
// E5 ECS v2 HIR verification helpers: value/component `new` effect exemption,
// `With`/`Without`/`Changed` filter `@component` validation, and `CommandBuffer` non-escape.
#pragma once

#include "unified-hir.h"
#include <vector>

namespace tsfg::unified {

/// Returns true if `e` was handled as a zero-alloc E5 ECS expression (`ecs_cmd` or value/component `new`).
bool isZeroAllocEcsV2Expr(const HirExpr &e, const HirProgram &prog);

/// Verify E5 ECS v2 invariants on `fn`:
/// - `With<T>`, `Without<T>`, `Changed<T>` filter components must reference `@component` types
///   (`r10-component-nonvalue`);
/// - `CommandBuffer` parameters are only allowed on `@system` functions and cannot escape direct
///   `ecs_cmd` receiver position (`r10-cmdbuf-escape`).
void verifyEcsV2Function(const HirFunction &fn, const HirProgram &prog,
                         std::vector<HirDiagnostic> &diags);

} // namespace tsfg::unified
