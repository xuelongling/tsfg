// SPDX-License-Identifier: MIT
#include "unified-mlir-aot.h"
#include "unified/aot/aot-module-ctx.h"

namespace tsfg::unified {

bool emitUnifiedMlirOrAot(const HirProgram &prog, const VerifiedEffects &effects,
                          const AotEmitOptions &opts, AotEmitResult &out,
                          std::string &errorOut) {
  return aot::emitUnifiedMlirOrAotImpl(prog, effects, opts, out, errorOut);
}

void registerUnifiedMlirDialects(mlir::DialectRegistry &registry) {
  aot::registerUnifiedMlirDialectsImpl(registry);
}

void loadUnifiedMlirDialects(mlir::MLIRContext &ctx) {
  aot::loadUnifiedMlirDialectsImpl(ctx);
}

bool emitUnifiedMlirOrAotWithContext(const HirProgram &prog, const VerifiedEffects &effects,
                                     const AotEmitOptions &opts, mlir::MLIRContext &ctx,
                                     AotEmitResult &out, std::string &errorOut) {
  return aot::emitUnifiedMlirOrAotWithContextImpl(prog, effects, opts, ctx, out, errorOut);
}

} // namespace tsfg::unified
