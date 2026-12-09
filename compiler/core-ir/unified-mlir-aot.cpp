// SPDX-License-Identifier: MIT
#include "unified-mlir-aot.h"
#include "unified/aot/aot-module-ctx.h"

namespace tsfg::unified {

bool emitUnifiedMlirOrAot(const HirProgram &prog, const VerifiedEffects &effects,
                          const AotEmitOptions &opts, AotEmitResult &out,
                          std::string &errorOut) {
  return aot::emitUnifiedMlirOrAotImpl(prog, effects, opts, out, errorOut);
}

} // namespace tsfg::unified
