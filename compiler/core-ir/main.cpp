// SPDX-License-Identifier: MIT
#include "unified-pipeline.h"
#include "llvm/ADT/StringRef.h"
#include "llvm/Support/raw_ostream.h"

int main(int argc, char **argv) {
  if (argc >= 2 && llvm::StringRef(argv[1]) == "--tsfg-unified-v1") {
    return tsfg::unified::runUnifiedPipelineCommand(argc, argv);
  }
  llvm::errs() << "[tsfg-core-ir] expected --tsfg-unified-v1 <options> with tsfg.hir.v1 JSON on stdin\n";
  return 2;
}
