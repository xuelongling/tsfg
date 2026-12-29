// SPDX-License-Identifier: MIT
#include "unified-bytecode.h"
#include "unified/bytecode/bc-builder.h"

namespace tsfg::unified {

bool emitUnifiedBytecode(const HirProgram &prog, const VerifiedEffects &effects,
                         const BytecodeEmitOptions &opts, BytecodeEmitResult &out,
                         std::string &errorOut) {
  return bc::emitUnifiedBytecodeImpl(prog, effects, opts, out, errorOut);
}

} // namespace tsfg::unified
