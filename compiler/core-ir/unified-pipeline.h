// SPDX-License-Identifier: MIT
// Unified `--tsfg-unified-v1` CLI Pipeline Entry Point.
#pragma once

namespace tsfg::unified {

// Execute `tsfg-core-ir.exe --tsfg-unified-v1 [options...]` reading `tsfg.hir.v1` (or ABI spec) JSON from stdin.
// Exit 0 on success, 2 on CLI/IO error, 3 on verification/compilation rejection.
int runUnifiedPipelineCommand(int argc, char **argv);

} // namespace tsfg::unified
